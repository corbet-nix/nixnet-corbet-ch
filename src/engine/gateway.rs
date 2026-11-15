// SPDX-License-Identifier: MIT OR Apache-2.0
//! Observing which gateway an uplink interface currently routes through, for
//! `gatewayPriority`. Kernel facts only: the IPv4 default route of the
//! interface, and the neighbour-table MAC of its gateway. No SSID, no
//! NetworkManager -- the same answer on any network stack that fills the
//! kernel's tables.
//!
//! The answer is three-way on purpose ([`Lookup`]). "This interface has no
//! default route" is a fact and forgets the gateway; "`ip` failed or hung"
//! is no news and keeps what was known; and a neighbour entry without a MAC
//! (STALE expiry, a FAILED re-probe) keeps the MAC learnt for that same
//! gateway address. A single empty lookup must not move the ranking: every
//! winner change rewrites the default routes, and each one breaks the open
//! connections whose source address belongs to the other uplink.

use std::net::Ipv4Addr;
use std::time::Duration;

use crate::subprocess;

/// Upper bound for each `ip` call. Probes run on their own worker thread,
/// outside the state lock, so a slow call delays only this transport's
/// result, and then by no more than this.
const IP_TIMEOUT: Duration = Duration::from_secs(2);

/// First `gateway` of `ip -4 -j route show default dev IFACE` output.
/// Returns only a valid IPv4 literal, so the value is safe to hand to `ip`
/// as an argument.
pub(super) fn parse_default_gateway(json: &str) -> Option<String> {
    let v: serde_json::Value = serde_json::from_str(json).ok()?;
    v.as_array()?
        .iter()
        .filter_map(|e| e.get("gateway")?.as_str())
        .find(|g| g.parse::<Ipv4Addr>().is_ok())
        .map(str::to_string)
}

/// First `lladdr` of `ip -j neigh show GW dev IFACE` output, lowercased.
/// A FAILED/INCOMPLETE neighbour entry has no `lladdr`, which is `None`.
pub(super) fn parse_neighbour_mac(json: &str) -> Option<String> {
    let v: serde_json::Value = serde_json::from_str(json).ok()?;
    v.as_array()?
        .iter()
        .filter_map(|e| e.get("lladdr")?.as_str())
        .next()
        .map(str::to_ascii_lowercase)
}

fn ip_json(ip: &str, args: &[&str]) -> Option<String> {
    let out = subprocess::run(ip, args, IP_TIMEOUT).ok()?;
    if out.timed_out || !out.status.success() {
        return None;
    }
    String::from_utf8(out.stdout).ok()
}

/// One observation of an interface's gateway.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Lookup {
    /// `ip` failed, timed out or printed something unparseable: no news.
    Unknown,
    /// The interface has no IPv4 default route through a gateway.
    NoGateway,
    /// The gateway's address, and its MAC when the neighbour table has one.
    Gateway { ip: String, mac: Option<String> },
}

/// The IPv4 default gateway `iface` currently uses, and its MAC (lowercase).
pub(super) fn lookup(ip_path: &str, iface: &str) -> Lookup {
    let ip = if ip_path.is_empty() { "ip" } else { ip_path };
    let Some(routes) = ip_json(ip, &["-4", "-j", "route", "show", "default", "dev", iface]) else {
        return Lookup::Unknown;
    };
    if serde_json::from_str::<serde_json::Value>(&routes).is_err() {
        return Lookup::Unknown;
    }
    let Some(gw) = parse_default_gateway(&routes) else {
        return Lookup::NoGateway;
    };
    let mac = ip_json(ip, &["-j", "neigh", "show", &gw, "dev", iface])
        .and_then(|n| parse_neighbour_mac(&n));
    Lookup::Gateway { ip: gw, mac }
}

/// Folds one [`Lookup`] into what the transport knew: (gateway address, MAC).
pub(super) fn fold(
    known: (Option<String>, Option<String>),
    seen: Lookup,
) -> (Option<String>, Option<String>) {
    match seen {
        Lookup::Unknown => known,
        Lookup::NoGateway => (None, None),
        Lookup::Gateway { ip, mac: Some(mac) } => (Some(ip), Some(mac)),
        // Same gateway address, MAC momentarily missing: keep the one learnt for it.
        Lookup::Gateway { ip, mac: None } if known.0.as_deref() == Some(ip.as_str()) => known,
        Lookup::Gateway { ip, mac: None } => (Some(ip), None),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn route_with_gateway() {
        let j = r#"[{"dst":"default","gateway":"192.168.1.1","dev":"wlan0","metric":600}]"#;
        assert_eq!(parse_default_gateway(j).as_deref(), Some("192.168.1.1"));
    }

    #[test]
    fn route_takes_the_first_entry_that_has_a_gateway() {
        let j = r#"[{"dst":"default","dev":"wwan0"},{"dst":"default","gateway":"10.0.0.1"}]"#;
        assert_eq!(parse_default_gateway(j).as_deref(), Some("10.0.0.1"));
    }

    #[test]
    fn route_without_gateway_or_empty_or_garbage() {
        assert_eq!(
            parse_default_gateway(r#"[{"dst":"default","dev":"wwan0"}]"#),
            None
        );
        assert_eq!(parse_default_gateway("[]"), None);
        assert_eq!(parse_default_gateway("not json"), None);
        assert_eq!(parse_default_gateway(r#"[{"gateway":"--evil"}]"#), None);
    }

    #[test]
    fn fold_keeps_the_mac_through_an_empty_neighbour_lookup_of_the_same_gateway() {
        let home = (
            Some("192.168.42.127".to_string()),
            Some("1c:ed:6f:82:14:65".to_string()),
        );
        let empty = Lookup::Gateway {
            ip: "192.168.42.127".into(),
            mac: None,
        };
        assert_eq!(fold(home.clone(), empty), home);
        assert_eq!(fold(home.clone(), Lookup::Unknown), home);
    }

    #[test]
    fn fold_forgets_on_no_gateway_and_on_a_different_gateway() {
        let home = (
            Some("192.168.42.127".to_string()),
            Some("1c:ed:6f:82:14:65".to_string()),
        );
        assert_eq!(fold(home.clone(), Lookup::NoGateway), (None, None));
        let other = Lookup::Gateway {
            ip: "10.0.0.1".into(),
            mac: None,
        };
        assert_eq!(
            fold(home.clone(), other),
            (Some("10.0.0.1".to_string()), None)
        );
        let same_ip_new_router = Lookup::Gateway {
            ip: "192.168.42.127".into(),
            mac: Some("aa:bb:cc:dd:ee:ff".into()),
        };
        assert_eq!(
            fold(home, same_ip_new_router),
            (
                Some("192.168.42.127".to_string()),
                Some("aa:bb:cc:dd:ee:ff".to_string())
            )
        );
    }

    #[test]
    fn neighbour_with_lladdr_is_lowercased() {
        let j = r#"[{"dst":"192.168.1.1","dev":"wlan0","lladdr":"1C:ED:6F:82:14:65","state":["REACHABLE"]}]"#;
        assert_eq!(parse_neighbour_mac(j).as_deref(), Some("1c:ed:6f:82:14:65"));
    }

    #[test]
    fn neighbour_without_lladdr_or_empty_or_garbage() {
        assert_eq!(
            parse_neighbour_mac(r#"[{"dst":"192.168.1.1","dev":"wlan0","state":["FAILED"]}]"#),
            None
        );
        assert_eq!(parse_neighbour_mac("[]"), None);
        assert_eq!(parse_neighbour_mac("{"), None);
    }
}
