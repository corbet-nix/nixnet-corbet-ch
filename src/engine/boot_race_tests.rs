// SPDX-License-Identifier: MIT OR Apache-2.0
//! TF-7 and TF-8, reproduced from the trace that motivated them
//! (2026-11-10, a laptop's first NFS mount of the boot): nixnetd restored
//! both `server` transports as up from the previous boot, with two
//! failures each from the shutdown; the first probes of the boot (no Wi-Fi
//! lease yet) failed together; applied one at a time, the first took the
//! LAN transport down and the winner moved onto the overlay 3 ms before the
//! overlay's own failure was applied; lastKnownGood then kept the overlay
//! address, which the mount resolved and waited on for its whole timeout.
//!
//! The probes here are exec probes of a script that succeeds exactly while
//! a switch file reads "up", so a test decides which network exists. The
//! script is run as `/bin/sh <script>` rather than executed itself, so a
//! concurrent fork in another test can never make it ETXTBSY.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use time::format_description::well_known::Rfc3339;

use super::tests::{add_transport, ago, new_peer_group, new_test_engine, TEST_BOOT_ID};
use super::{next_slot, Engine, EngineState, Group, GroupKind, TransportState};
use crate::config;
use crate::shutdown::Shutdown;

const LAN: &str = "192.0.2.6";
const OVERLAY: &str = "100.64.0.6";

/// A transport whose probe succeeds while `<dir>/<name>.net` reads "up".
/// Returns its index and the switch file.
fn switchable(
    g: &mut Group,
    dir: &Path,
    priority: i64,
    address: &str,
    name: &str,
) -> (usize, PathBuf) {
    let idx = add_transport(g, priority, address);
    let switch = dir.join(format!("{name}.net"));
    std::fs::write(&switch, "down").unwrap();
    let script = dir.join(format!("{name}-probe.sh"));
    std::fs::write(
        &script,
        format!("test \"$(cat '{}')\" = up\n", switch.display()),
    )
    .unwrap();
    let tr = &mut g.transports[idx];
    tr.spec.probe.method = "exec".into();
    tr.spec.probe.exec = format!("/bin/sh {}", script.display());
    tr.spec.probe.timeout_ms = 5000;
    tr.spec.probe.interval_ms = 3000;
    tr.spec.probe.up_threshold = 2;
    tr.spec.probe.down_threshold = 3;
    (idx, switch)
}

fn set(switch: &Path, up: bool) {
    std::fs::write(switch, if up { "up" } else { "down" }).unwrap();
}

/// The laptop's `server` peer: LAN first, overlay second, lastKnownGood
/// with the production bound.
fn server_group(dir: &Path) -> (Group, (usize, PathBuf), (usize, PathBuf)) {
    let mut g = new_peer_group("server", 0, config::ON_ALL_DOWN_LAST_KNOWN_GOOD);
    g.max_age_sec = Some(900);
    let lan = switchable(&mut g, dir, 10, LAN, "lan");
    let overlay = switchable(&mut g, dir, 50, OVERLAY, "overlay");
    (g, lan, overlay)
}

/// state.json as the previous boot left it at shutdown: both transports
/// still up, two failures each (the network went before the daemon did),
/// the LAN address published and confirmed half a minute earlier.
fn write_previous_boot_state(path: &Path, boot_id: &str) {
    write_state(path, boot_id, 2, 2);
}

/// The same file with chosen failure counts for LAN and overlay.
fn write_state(path: &Path, boot_id: &str, lan_failures: i64, overlay_failures: i64) {
    let confirmed = ago(30).format(&Rfc3339).unwrap();
    std::fs::write(
        path,
        format!(
            r#"{{
  "bootId": "{boot_id}",
  "peers": {{
    "server": {{
      "winnerId": "{LAN}",
      "winnerSince": "{confirmed}",
      "confirmedAt": "{confirmed}",
      "degraded": false,
      "lastPublishedAddress": "{LAN}",
      "transports": [
        {{ "id": "{LAN}", "state": "up", "consecutiveSuccess": 0, "consecutiveFailure": {lan_failures}, "address": "{LAN}", "lastSuccessAt": "{confirmed}" }},
        {{ "id": "{OVERLAY}", "state": "up", "consecutiveSuccess": 0, "consecutiveFailure": {overlay_failures}, "address": "{OVERLAY}", "lastSuccessAt": "{confirmed}" }}
      ]
    }}
  }},
  "uplinks": {{}}
}}
"#
        ),
    )
    .unwrap();
}

/// Startup as `Engine::new` performs it, over `group`, from whatever
/// state.json is on disk.
fn start(eng: &Engine, group: Group) {
    let mut state = EngineState {
        peers: HashMap::from([("server".to_string(), group)]),
        uplinks: HashMap::new(),
        ..Default::default()
    };
    Engine::load_state(&eng.state_path, &mut state, &eng.boot_id);
    *eng.state.lock().unwrap() = state;
    eng.publish_restored_peers();
}

/// One tick the way the workers run it: every listed transport is marked
/// in flight for the same slot, then the results are applied ONE AT A
/// TIME, in the given order -- the interleaving of the trace.
fn tick(eng: &Engine, order: &[usize], slot: Instant) {
    {
        let mut state = eng.state.lock().unwrap();
        let g = state.group_mut(GroupKind::Peer, "server");
        for &i in order {
            g.transports[i].tick = Some(slot);
        }
    }
    for &i in order {
        eng.probe_once(GroupKind::Peer, "server", i);
    }
}

fn group(eng: &Engine) -> std::sync::MutexGuard<'_, EngineState> {
    eng.state.lock().unwrap()
}

fn published(dir: &tempfile::TempDir) -> String {
    std::fs::read_to_string(dir.path().join("hosts")).unwrap_or_default()
}

/// TF-7: boot with an old state -- nothing counts as up before a probe of
/// this boot, and the first tick, in which every probe fails, changes no
/// winner and keeps the previous boot's address published.
#[test]
fn a_boot_with_old_state_counts_nothing_as_up_before_a_probe() {
    let (eng, dir) = new_test_engine();
    let (g, (lan, lan_net), (overlay, _overlay_net)) = server_group(dir.path());
    write_previous_boot_state(&eng.state_path, "the-previous-boot");
    start(&eng, g);

    {
        let state = group(&eng);
        let g = &state.peers["server"];
        for tr in &g.transports {
            assert_eq!(
                tr.state,
                TransportState::Unknown,
                "{} restored as {:?}",
                tr.id,
                tr.state
            );
            assert_eq!(
                (tr.consecutive_success, tr.consecutive_failure),
                (0, 0),
                "{}",
                tr.id
            );
        }
        assert_eq!(g.winner, None, "a winner restored into a new boot");
        assert_eq!(g.carried_over, Some(lan));
        assert_eq!(g.last_published_addr, LAN);
    }
    assert!(
        published(&dir).contains(LAN),
        "the boot seed was dropped:\n{}",
        published(&dir)
    );

    // status.json, what nixnetctl and every health reader see: nothing up.
    eng.write_status(true);
    let status = std::fs::read_to_string(dir.path().join("status.json")).unwrap();
    assert!(
        !status.contains("\"up\""),
        "status reports liveness nobody measured:\n{status}"
    );

    // The trace's first tick: both fail at once (ENETUNREACH), LAN applied first.
    tick(&eng, &[lan, overlay], Instant::now());
    {
        let state = group(&eng);
        let g = &state.peers["server"];
        assert_eq!(g.winner, None, "the first failing tick elected a winner");
        assert_eq!(g.transports[lan].state, TransportState::Unknown);
        assert_eq!(g.transports[overlay].state, TransportState::Unknown);
        assert_eq!(
            g.last_published_addr, LAN,
            "the address flipped on a failing tick"
        );
        assert_eq!(
            g.carried_over,
            Some(lan),
            "one missed probe is not a failure (threshold 3)"
        );
    }
    assert!(published(&dir).contains(LAN));
    assert!(
        !published(&dir).contains(OVERLAY),
        "published the overlay:\n{}",
        published(&dir)
    );

    // The lease arrives: LAN earns up in two probes of THIS boot and is elected.
    set(&lan_net, true);
    tick(&eng, &[lan, overlay], Instant::now());
    assert_eq!(
        group(&eng).peers["server"].winner,
        None,
        "up after one probe (threshold 2)"
    );
    tick(&eng, &[lan, overlay], Instant::now());
    let state = group(&eng);
    let g = &state.peers["server"];
    assert_eq!(g.transports[lan].state, TransportState::Up);
    assert_eq!(g.winner, Some(lan));
    assert_eq!(
        g.carried_over, None,
        "an election in this boot supersedes the carried entry"
    );
    assert_eq!(g.last_published_addr, LAN);
}

/// TF-8: inside one boot, LAN (the winner) failing its third probe and the
/// overlay its first, in the same tick. Applied one at a time, the LAN
/// result alone made the overlay -- not yet failed -- look like a healthy
/// place to go, and the winner moved onto it on that intermediate state.
/// Decided once, on the whole tick, nothing moves.
#[test]
fn both_transports_failing_in_one_tick_change_no_winner() {
    let (eng, dir) = new_test_engine();
    let (g, (lan, _), (overlay, _)) = server_group(dir.path());
    write_state(&eng.state_path, TEST_BOOT_ID, 2, 0); // a restart: liveness restores
    start(&eng, g);
    assert_eq!(group(&eng).peers["server"].winner, Some(lan));

    let slot = Instant::now();
    {
        let mut state = group(&eng);
        let g = state.group_mut(GroupKind::Peer, "server");
        g.transports[lan].tick = Some(slot);
        g.transports[overlay].tick = Some(slot);
    }
    eng.probe_once(GroupKind::Peer, "server", lan);
    {
        // The intermediate state: LAN is down, the overlay's result of the
        // same tick has not been applied. Nothing may be decided on it.
        let state = group(&eng);
        let g = &state.peers["server"];
        assert_eq!(g.transports[lan].state, TransportState::Down);
        assert_eq!(g.transports[overlay].consecutive_failure, 0);
        assert_eq!(g.winner, Some(lan), "decided on half a tick");
        assert_eq!(g.last_published_addr, LAN);
    }
    assert!(!published(&dir).contains(OVERLAY));

    eng.probe_once(GroupKind::Peer, "server", overlay);
    {
        let state = group(&eng);
        let g = &state.peers["server"];
        assert_eq!(g.transports[overlay].consecutive_failure, 1);
        assert_eq!(
            g.winner,
            Some(lan),
            "moved onto a transport that failed in this tick"
        );
        assert_eq!(g.last_published_addr, LAN);
    }
    assert!(
        !published(&dir).contains(OVERLAY),
        "published the overlay:\n{}",
        published(&dir)
    );

    // Two more shared ticks: the overlay reaches down, the group degrades,
    // and lastKnownGood holds the LAN address, never the overlay's.
    tick(&eng, &[lan, overlay], Instant::now());
    tick(&eng, &[lan, overlay], Instant::now());
    let state = group(&eng);
    let g = &state.peers["server"];
    assert_eq!(g.transports[overlay].state, TransportState::Down);
    assert!(g.degraded);
    assert_eq!(g.winner, Some(lan));
    assert_eq!(g.last_published_addr, LAN);
    drop(state);
    assert!(published(&dir).contains(LAN));
    assert!(!published(&dir).contains(OVERLAY));
}

/// TF-8's race: the sibling scheduled for the same slot has not woken up
/// yet when the first result arrives (a connect to an unreachable network
/// fails in microseconds). It still belongs to the tick and is waited for.
#[test]
fn a_sibling_still_waking_for_the_same_slot_is_waited_for() {
    let (eng, dir) = new_test_engine();
    let (g, (lan, _), (overlay, _)) = server_group(dir.path());
    write_state(&eng.state_path, TEST_BOOT_ID, 2, 0);
    start(&eng, g);

    let slot = Instant::now();
    {
        let mut state = group(&eng);
        let g = state.group_mut(GroupKind::Peer, "server");
        g.transports[lan].tick = Some(slot);
        g.transports[overlay].next_probe_due = Some(slot); // not started yet
    }
    eng.probe_once(GroupKind::Peer, "server", lan);
    {
        let state = group(&eng);
        let g = &state.peers["server"];
        assert_eq!(g.transports[lan].state, TransportState::Down);
        assert_eq!(
            g.winner,
            Some(lan),
            "decided before the scheduled sibling reported"
        );
    }

    // The sibling wakes, runs the slot, and its result completes the tick.
    {
        let mut state = group(&eng);
        let g = state.group_mut(GroupKind::Peer, "server");
        g.transports[overlay].next_probe_due = None;
        g.transports[overlay].tick = Some(slot);
    }
    eng.probe_once(GroupKind::Peer, "server", overlay);
    let state = group(&eng);
    let g = &state.peers["server"];
    assert_eq!(g.transports[overlay].consecutive_failure, 1);
    assert_eq!(
        g.winner,
        Some(lan),
        "moved onto a transport that failed in this tick"
    );
    assert!(g.failover_held);
    drop(state);
    assert!(!published(&dir).contains(OVERLAY));
}

/// TF-8 without a shared tick (transports on different intervals, or a
/// probe that returned late): the winner never moves onto a transport whose
/// own latest probe failed, so lastKnownGood cannot pin one.
#[test]
fn no_failover_onto_a_transport_whose_latest_probe_failed() {
    let (eng, dir) = new_test_engine();
    let (g, (lan, _), (overlay, overlay_net)) = server_group(dir.path());
    write_previous_boot_state(&eng.state_path, TEST_BOOT_ID);
    start(&eng, g);

    // Results applied separately, no tick in common, LAN first.
    eng.probe_once(GroupKind::Peer, "server", lan);
    {
        let state = group(&eng);
        let g = &state.peers["server"];
        assert_eq!(g.transports[lan].state, TransportState::Down);
        assert_eq!(g.transports[overlay].state, TransportState::Up);
        assert_eq!(g.transports[overlay].consecutive_failure, 2);
        assert_eq!(g.winner, Some(lan), "failed over onto a failing transport");
        assert!(g.failover_held);
    }
    eng.probe_once(GroupKind::Peer, "server", overlay);
    {
        let state = group(&eng);
        let g = &state.peers["server"];
        assert!(g.degraded);
        assert_eq!(g.winner, Some(lan));
        assert_eq!(g.last_published_addr, LAN);
    }

    // The boundary: a healthy overlay is failed over to at once (TF-1's
    // escape is not delayed by this rule).
    set(&overlay_net, true);
    eng.probe_once(GroupKind::Peer, "server", overlay);
    eng.probe_once(GroupKind::Peer, "server", overlay);
    let state = group(&eng);
    let g = &state.peers["server"];
    assert_eq!(g.transports[overlay].state, TransportState::Up);
    assert_eq!(g.winner, Some(overlay));
    assert_eq!(g.last_published_addr, OVERLAY);
    assert!(!g.failover_held);
}

/// TF-7's other half: the address carried over from the previous boot is
/// withdrawn once its own transport has failed in THIS boot -- under either
/// policy -- and not before (one missed probe is not a failure).
#[test]
fn a_carried_over_address_is_withdrawn_once_its_transport_fails_in_this_boot() {
    for policy in [
        config::ON_ALL_DOWN_LAST_KNOWN_GOOD,
        config::ON_ALL_DOWN_UNPUBLISH,
    ] {
        let (eng, dir) = new_test_engine();
        let (mut g, (lan, _), (overlay, _)) = server_group(dir.path());
        g.on_all_down = policy.to_string();
        write_previous_boot_state(&eng.state_path, "the-previous-boot");
        start(&eng, g);

        for n in 1..=2 {
            tick(&eng, &[lan, overlay], Instant::now());
            assert!(
                published(&dir).contains(LAN),
                "{policy}: withdrawn after {n} missed probe(s)"
            );
        }
        tick(&eng, &[lan, overlay], Instant::now());
        let state = group(&eng);
        let g = &state.peers["server"];
        assert_eq!(g.transports[lan].state, TransportState::Down);
        assert_eq!(g.carried_over, None, "{policy}");
        assert_eq!(
            g.last_published_addr, "",
            "{policy}: kept an address its transport failed in this boot"
        );
        drop(state);
        assert!(
            !published(&dir).contains(LAN),
            "{policy}:\n{}",
            published(&dir)
        );
    }
}

/// TF-7, srv's shape: the preferred LAN leg probes every 10 s, the overlay
/// every 3 s, so after a reboot the overlay earns up first. While the carried
/// LAN entry's own transport passes every probe of this boot, the overlay is
/// not elected over it; the LAN's next result settles it. Any failure of the
/// carried transport ends the hold at once.
#[test]
fn a_faster_lower_ranked_transport_does_not_displace_the_carried_entry() {
    for lan_comes_up in [true, false] {
        let (eng, dir) = new_test_engine();
        let (g, (lan, lan_net), (overlay, overlay_net)) = server_group(dir.path());
        write_previous_boot_state(&eng.state_path, "the-previous-boot");
        start(&eng, g);
        set(&lan_net, true);
        set(&overlay_net, true);

        // One LAN probe (it passes), two overlay probes: the overlay is up.
        eng.probe_once(GroupKind::Peer, "server", lan);
        eng.probe_once(GroupKind::Peer, "server", overlay);
        eng.probe_once(GroupKind::Peer, "server", overlay);
        {
            let state = group(&eng);
            let g = &state.peers["server"];
            assert_eq!(g.transports[overlay].state, TransportState::Up);
            assert_eq!(g.transports[lan].state, TransportState::Unknown);
            assert_eq!(
                g.winner, None,
                "a lower-ranked leg displaced the carried entry"
            );
            assert_eq!(g.last_published_addr, LAN);
        }
        assert!(!published(&dir).contains(OVERLAY));

        set(&lan_net, lan_comes_up);
        eng.probe_once(GroupKind::Peer, "server", lan);
        let state = group(&eng);
        let g = &state.peers["server"];
        if lan_comes_up {
            assert_eq!(g.winner, Some(lan));
            assert_eq!(g.last_published_addr, LAN);
        } else {
            // The carried transport failed a probe: the hold ends, the
            // overlay that is up and passing is elected.
            assert_eq!(g.winner, Some(overlay));
            assert_eq!(g.last_published_addr, OVERLAY);
        }
        assert_eq!(g.carried_over, None);
    }
}

/// A carried-over entry survives a daemon restart inside the boot (the
/// state file now names this boot), instead of reading as an entry with no
/// owner and being dropped.
#[test]
fn a_carried_over_address_survives_a_restart_inside_the_boot() {
    let (eng, dir) = new_test_engine();
    let (g, (lan, _), _) = server_group(dir.path());
    write_previous_boot_state(&eng.state_path, "the-previous-boot");
    start(&eng, g);
    eng.save_state(true);

    // The same configuration, started again in the same boot.
    let (g, _, _) = server_group(dir.path());
    let mut state = EngineState {
        peers: HashMap::from([("server".to_string(), g)]),
        uplinks: HashMap::new(),
        ..Default::default()
    };
    Engine::load_state(&eng.state_path, &mut state, TEST_BOOT_ID);
    let g = &state.peers["server"];
    assert_eq!(g.winner, None);
    assert_eq!(g.carried_over, Some(lan));
    assert_eq!(g.last_published_addr, LAN);
    assert!(g
        .transports
        .iter()
        .all(|tr| tr.state == TransportState::Unknown));
}

/// The real worker path: `run` with the previous boot's state on disk and
/// no network. The first tick is shared by both workers and changes
/// nothing; before this fix it took both transports down and could leave
/// the overlay published.
#[test]
fn the_first_tick_after_a_boot_publishes_no_flip() {
    let (eng, dir) = new_test_engine();
    let (mut g, _, _) = server_group(dir.path());
    for tr in &mut g.transports {
        tr.spec.probe.interval_ms = 60_000; // exactly one tick inside this test
    }
    write_previous_boot_state(&eng.state_path, "the-previous-boot");
    {
        let mut state = EngineState {
            peers: HashMap::from([("server".to_string(), g)]),
            uplinks: HashMap::new(),
            ..Default::default()
        };
        Engine::load_state(&eng.state_path, &mut state, &eng.boot_id);
        *eng.state.lock().unwrap() = state;
    }
    let eng = Arc::new(eng);
    let shutdown = Shutdown::new();
    let runner = Arc::clone(&eng);
    let sd = shutdown.clone();
    let started = Instant::now();
    let handle = std::thread::spawn(move || runner.run(sd));

    // Both workers have finished their first probe once each is scheduled
    // for its second slot, a minute out.
    let deadline = started + Duration::from_secs(10);
    let completed = loop {
        let done = {
            let state = eng.state.lock().unwrap();
            state.peers["server"].transports.iter().all(|tr| {
                tr.next_probe_due
                    .is_some_and(|due| due >= started + Duration::from_secs(30))
            })
        };
        if done || Instant::now() >= deadline {
            break done;
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    shutdown.trigger();
    handle.join().unwrap();
    assert!(completed, "the first tick did not complete");

    let state = eng.state.lock().unwrap();
    let g = &state.peers["server"];
    for tr in &g.transports {
        assert_eq!(
            (tr.state, tr.consecutive_failure),
            (TransportState::Unknown, 1),
            "{}",
            tr.id
        );
    }
    assert_eq!(g.winner, None);
    assert_eq!(g.last_published_addr, LAN);
    drop(state);
    assert!(published(&dir).contains(LAN));
    assert!(!published(&dir).contains(OVERLAY));
}

/// Uplinks: a winner restored into a new boot would re-assert a route
/// ranking at startup that no probe of this boot measured.
#[test]
fn a_reboot_restores_no_uplink_winner() {
    let (eng, _dir) = new_test_engine();
    std::fs::write(
        &eng.state_path,
        r#"{"bootId":"the-previous-boot","peers":{},"uplinks":{"internet":{"winnerId":"wlan0",
           "transports":[{"id":"wlan0","state":"up","consecutiveSuccess":2},{"id":"wwan0","state":"up","consecutiveSuccess":2}]}}}"#,
    )
    .unwrap();
    let mut g = super::tests::new_uplink_group(10_000, 100, 50);
    super::tests::add_uplink_transport(&mut g, 10, "wlan0");
    super::tests::add_uplink_transport(&mut g, 20, "wwan0");
    let mut state = EngineState {
        peers: HashMap::new(),
        uplinks: HashMap::from([("internet".to_string(), g)]),
        ..Default::default()
    };
    Engine::load_state(&eng.state_path, &mut state, &eng.boot_id);
    let g = &state.uplinks["internet"];
    assert_eq!(g.winner, None);
    assert_eq!(g.carried_over, None, "uplinks publish no address to carry");
    assert!(g
        .transports
        .iter()
        .all(|tr| tr.state == TransportState::Unknown));
    assert!(super::uplink_ranking(g).is_empty());
}

/// TF-8's schedule: workers share the grid `epoch + k * interval`, so equal
/// intervals always share slots, unequal ones share their common
/// multiples, and an overrun coalesces onto the grid instead of re-phasing.
#[test]
fn workers_probe_on_one_shared_grid() {
    let epoch = Instant::now();
    let s = Duration::from_secs;
    // On time: the next slot.
    assert_eq!(next_slot(epoch, s(3), epoch, epoch + s(1)), epoch + s(3));
    // Late by more than an interval: the latest slot that has begun.
    assert_eq!(
        next_slot(epoch, s(3), epoch, epoch + Duration::from_millis(7500)),
        epoch + s(6)
    );
    // A 3 s and a 10 s worker meet exactly at 30 s.
    let mut a = epoch;
    for _ in 0..10 {
        a = next_slot(epoch, s(3), a, a);
    }
    let mut b = epoch;
    for _ in 0..3 {
        b = next_slot(epoch, s(10), b, b);
    }
    assert_eq!(a, b);
    assert_eq!(a, epoch + s(30));
}
