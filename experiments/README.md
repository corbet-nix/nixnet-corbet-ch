# Experiments

Throwaway trials: spikes, one-off scripts, measurements not yet worth
writing up properly. Nothing here is guaranteed to work, be maintained, or
survive the next cleanup pass. If something in here turns out to matter,
distill the actual finding into [`../studies/`](../studies/README.md) and
let the experiment stay disposable (or delete it).

This is also the open-questions ledger for nixnet's own judgment calls —
every entry below corresponds to a default or design choice that's
reasoned, not measured. Results feed back into `modules/core.nix`'s
defaults or `docs/providers.md`'s deviation notes as they close.

nixnet runs in production, so these are no longer blocked on "nobody has
deployed this" — they are blocked on someone doing the measurement.
Entries marked **closed** below were settled against a real deployment;
the rest are still open, and each says what specifically it needs.

## 001 — is 3000ms the right default probe interval?

**Question:** `nixnet.daemon.defaultProbe.intervalMs` defaults to
3000. Is that actually a good default for the two motivating scenarios —
a laptop roaming between WiFi networks (uplinks) and a server occasionally
losing its overlay VPN (peers) — or too slow/too chatty for either?

**Hypothesis:** 3s is a reasonable middle ground (the README's
[Non-goals (v1)](../README.md#non-goals-v1) already frames sub-second
failover as an explicit non-goal), but a laptop's
WiFi-roam or sleep/wake transition is a fundamentally different failure
shape (near-instant interface flap) than a server's overlay VPN drifting
(gradual, minutes-scale) — one fixed default for both may be leaving
something on the table in one direction or the other.

**Method sketch:** instrument `nixnetd` to log probe-to-detection latency
against a real WiFi-roam event (e.g. `NetworkManager` reassociating) and
compare against the same instrumentation on an overlay-VPN kill/restore
cycle. Both failure shapes now occur on hosts actually running nixnet —
the instrumentation is what's missing, not the deployment.

**Status:** open.

## 002 — is `minHoldMs` (10s peers / 15s uplinks) the right hysteresis floor?

**Question:** are the peer/uplink `hysteresis.minHoldMs` defaults tuned
against anything, or just picked to "feel" damped enough?

**Hypothesis:** picked, not measured — no measurement backs
either number. A principled alternative worth testing: derive the floor
from the *other* thresholds already in play (e.g.
`downThreshold * intervalMs`, so the hold window scales with how long it
already takes to detect a failure in the first place) rather than a fixed
constant that's right for the default cadence and wrong for anyone who
overrides `intervalMs`.

**Method sketch:** a synthetic flapping transport (alternates healthy/dead
on a controlled cadence) against both a fixed-constant and a
derived-from-thresholds `minHoldMs`, comparing route/hosts-file churn
count over a fixed test window.

**Status:** open.

## 003 — privileged raw ICMP vs unprivileged `ping_group_range` SOCK_DGRAM

**Question:** `src/probe/icmp.rs`'s ICMP prober uses privileged raw
sockets (`Socket::new(Domain::IPV4, Type::RAW, Some(Protocol::ICMPV4))`,
needs `CAP_NET_RAW`) — capability-gated, so the grant only happens when
some transport actually uses ICMP or `bindToInterface`. Linux also
supports unprivileged `SOCK_DGRAM` ICMP (via
`net.ipv4.ping_group_range`), which a plain `Type::DGRAM` +
`Protocol::ICMPV4` socket also supports. Would defaulting to that — where
the sysctl happens to already permit it — let more peers-plus-ICMP
installs stay in the zero-capability common case the README's
[Security](../README.md#security) section describes?

**Hypothesis:** unlikely to be a clean win — `ping_group_range` is a
host-wide sysctl nixnet doesn't control and can't assume is set, and
falling back between the two modes per-host adds real complexity for a
capability grant that's already automatic and narrow. Worth a real
comparison before ruling it out, though.

**Status:** open.

## 004 — `SO_BINDTODEVICE` cost/behavior on a real WiFi/cellular pair

**Question:** `src/probe/bind_linux.rs`'s module doc justifies
`probe.bindToInterface` + `SO_BINDTODEVICE` as necessary because "an
unbound probe could succeed via the wrong interface and mask that the
'real' one is dead." True in principle — never verified against a real
dual-uplink laptop with actual
WiFi + cellular interfaces, where NetworkManager's own routing-policy
rules might already interact with `SO_BINDTODEVICE` in a way worth
knowing about before this ships anywhere real.

**Status:** open.

## 005 — one coarse `Mutex` vs per-transport locks, at scale

**Question:** `src/engine/mod.rs` uses a single `Engine.state: Mutex<..>`
guarding all group/transport state (see the module doc comment's
reasoning: this workload ticks in seconds, a handful of transports, one
lock is simpler and costs nothing observable). At what transport count
does that stop being true — does many hosts (dozens of peers, each
with several transports) start to see probe-tick jitter from lock
contention against `publish_peers_locked`'s file I/O?

**Method sketch:** a synthetic config with O(100) transports, instrumented
tick-to-tick jitter measurement, before deciding whether per-group (not
necessarily per-transport) locking is warranted.

**Status:** open.

## 006 — `netbird status --json` field paths are unverified against a real install

**Question:** `modules/netbird-provider.nix`'s address-probe, drift-check,
and reprovision scripts all parse `netbird status --json` with `jq`
expressions like `.managementState.url // .management.url` and
`.peers[].fqdn // .peers[].hostName` — written defensively (trying a
couple of plausible field-name variants) from the CLI's documented
behavior, not from a captured real payload.

**Hypothesis:** the overall drift-detection *logic* (config.json
presence/validity, management-URL mismatch, NeedsLogin, interface
absence) is sound regardless of exact field names, but the specific `jq`
paths may need a one-time correction against a real `netbird status
--json` payload before first real deployment.

**Status: closed.** The hypothesis held: the drift-detection logic was
sound and the `jq` paths needed exactly the one-time correction this
entry predicted. Corrected against a real `netbird status --json` payload
from NetBird v0.74.3 — the address probe now queries the control socket
rather than reading `config.json` directly, and the identity-health check
matches that version's actual schema. See the `netbird-provider` commits
that landed those two fixes.

## 007 — NetworkManager metric-assignment churn, in practice

**Question:** nixnet's `ip route replace ... metric` can fight
NetworkManager's own automatic metric assignment on link-up/DHCP-renewal,
an accepted, un-fully-solved rough edge. How often does this actually
produce visible
journal churn on a real dual-uplink machine, and is it bad enough in
practice to warrant `NetworkManager.conf`'s
`ipv4.route-metric`/`ipv6.route-metric` being set to a fixed value as a
documented companion recommendation (not a nixnet feature — just
guidance) wherever nixnet manages uplink metrics?

**Status:** open.

## 008 — NetBird REST API `/policies` and `/routes` field paths are unverified against a real account

**Question:** `modules/netbird-access-model.nix`'s audit script parses
`GET /policies` (`.rules[0].sources`/`.destinations`/`.bidirectional`)
and `GET /routes` (`.network`/`.groups`) with `jq` expressions written
from NetBird's documented REST API shape — same caveat as #006, but for
the HTTP API instead of the CLI's `--json` output. #006 closing does not
close this one: `netbirdGroupReconcile`'s `/groups` calls run against a
real account daily, but `netbirdAccessModel`'s `/policies` and `/routes`
audit is the one module in this repo nothing enables yet, so precisely
these two field-path sets remain unexercised.

**Hypothesis:** the one-rule-per-policy assumption matches this
project's own usage pattern (a named policy = one directional edge —
`internal-mesh`, `internal-to-external`, one `grant-<device>-<nibble>`
per grant) and the field names are the documented ones, but neither has
been checked against a captured real payload.

**Status:** open — flagged explicitly (see the module's own header)
rather than silently assumed correct. A field-path miss degrades to
"can't confirm this one, logged and skipped," never a false
DIVERGENCE report, so the failure mode is annoying, not misleading.

## 009 — can a lighter overlay replace NetBird as the overlay provider?

**Question:** `netbird-provider` is the only overlay nixnet ships. NetBird's
agent costs 50-75 MiB RSS idle on a server, and far more on a box without
TUN, where it has to run its whole network stack in userspace (61 MiB idle,
115 MiB under bulk load on a 250 MB unprivileged PaaS box). A cheap enough
overlay could run on every host, small boxes and embedded devices included.
Can one replace NetBird everywhere, or only on small boxes (a hybrid), and
which?

**Known so far (2026-11-23):**

- *RAM:* yggstack (Yggdrasil, userspace, no TUN) measured 15 MiB idle and
  25-33 MiB under the same load where NetBird reached 115 MiB. On a server
  with TUN the gap is small: yggdrasil-go 35 MiB against NetBird 50 MiB.
  wireproxy (wireguard-go + gVisor netstack) grows from 12 to about 80 MiB
  under load; onetun was killed under load (likely unbounded buffering).
- *Data path (measured 2026-11-23, two nodes in one datacenter, one run each):* the raw link
  carries 3.92 / 4.24 Gbit/s (1 / 4 streams). NetBird reaches 1.19 / 1.43, and plain kernel
  WireGuard the same (1.02 / 1.34 at MTU 1420, 1.36 / 1.30 at MTU 1280), so the ceiling is
  WireGuard's cost on these nodes, not NetBird's configuration. yggdrasil-go over TCP: 1.20 / 1.56;
  over QUIC 0.40 / 0.57 (no latency gain on a clean link). **Yggdrasil-ng (Rust): 1.58 / 2.00 at
  2.3 s of process CPU per GB (yggdrasil-go: 4) and 2-5 MiB idle, 10-17 MiB under load (NetBird:
  about 50), with its IPv4 crypto-key routing working at 1.85 / 2.03**, but the worst p99
  (13.9 ms; 34 ms over CKR; NetBird 6.45). Nebula with defaults (one routine, MTU 1300): 0.52 / 0.34,
  needs tuning before it can be judged. Idle traffic with one peer: 0.01-0.05 MB/h for every
  userspace overlay. Yggdrasil-ng's link to a yggdrasil-go node came up but carried no data within
  11 s, so it doesn't interoperate (the Go-based mobile apps couldn't join).
- *Latency:* Yggdrasil's p99 tail (54 ms against 1.9 ms on one pair) has
  three likely causes: TCP-in-TCP head-of-line blocking on TCP/TLS
  peerings, spanning-tree detours, and Go GC pauses. QUIC peering removes
  the first; a Rust implementation removes the third.
- *Subnet routing:* crypto-key routing (`TunnelRouting`) was removed in
  yggdrasil-go 0.4.0 (2021-07-04); 0.5.15 has no such option, and answers
  describing it describe 0.3.x. What remains: Yggdrasil-ng (a Rust rewrite)
  has CKR again; "4via6" NAT64 (Jool or TAYGA) on the node in front of an
  IPv4 network, mapping a /96 of its own routed 300::/64; ip6gre/ip6gretap
  over the Yggdrasil addresses (upstream's own recommendation); the node's
  routed 300::/64 via radvd for IPv6 devices. nixpkgs has modules for tayga,
  jool, radvd, yggdrasil and `networking.greTunnels` (type `tun6`/`tap6`).
- *Exit node:* IPv4 only, via DNS64 plus NAT64; Yggdrasil carries only
  200::/7, so there is no IPv6 exit.
- *NAT to NAT:* yggdrasil-go does no hole punching and routes through
  public peers. yggdrasil-jumper (Rust, in nixpkgs) hole-punches direct
  bridges over TCP and QUIC through the admin API, using STUN for address
  discovery only.
- *Access control:* Yggdrasil has none of its own (it removed its session
  firewall in 0.4 and points to the OS firewall). The equivalent of NetBird
  policies would be nftables rules generated from the same declared access
  model, keyed on the key-derived Yggdrasil addresses. That is
  `nixnet.firewall`'s territory.

- *Round 2 (same pair, 1000 idle pings plus pings under 4-stream load):* Yggdrasil-ng at its
  default TUN MTU 65535 reached 2.51 Gbit/s on one stream (NetBird 1.15) at about a quarter of
  NetBird's host CPU per GB above the raw baseline, with 2 MiB idle and at most 21 MiB under load.
  Its price is latency: p99 15 ms idle (NetBird 5) and 114 ms under load (NetBird 25). At MTU 1420
  it collapses to 0.2 Gbit/s, so it must keep 65535. Userspace wireguard-go with offloads is no fix
  for NetBird (0.77 Gbit/s on four streams, 192-235 MiB under load, p99 139 ms under load); Nebula
  tuned (four routines, MTU 1400) still does about 0.5 Gbit/s.
- *Hole punching for Yggdrasil-ng:* yggdrasil-jumper's admin calls match Yggdrasil-ng's in names and
  shapes. The blocker is framing: ng expects newline-terminated requests, and yggdrasilctl/jumper
  send bare JSON. With a newline-appending shim the jumper connects. The fix is about 10 lines in ng.
  Only TCP bridges (no QUIC in ng); untested through a real NAT.
- *TUN-less Yggdrasil-ng:* upstream PR #43 (opened 2026-11-03, "library mode": smoltcp userspace
  stack, SOCKS5, forwarding, no TUN, no root) is open and unmerged.

- *Round 3, the latency tail:* it is CPU scheduling under load, not queueing. Yggdrasil-ng stock
  at `Nice=-5` cut the p99 under load from 104 to 45 ms (NetBird 31) and the p95 from 54 to 28,
  with 2.27 / 2.62 Gbit/s. `TCP_NOTSENT_LOWAT` on the link sockets (a test patch) barely helped
  (16 KiB: p99 93 ms). ng's built-in QUIC link (one bidirectional stream) was worse (p99 299 ms,
  0.94 Gbit/s on four streams). The idle tail is noise between runs, about at parity with NetBird
  (6.7 against 5.1 ms p99). On a busy host the daemon needs a CPU priority, because kernel
  WireGuard runs in softirq.
- *Idle traffic, 4-node full mesh (3 links each):* Yggdrasil-ng about 50 kB/h per link, yggdrasil-go
  about 18, a quiet WireGuard peer about 12 (data plane only). NetBird's whole agent measured
  7.4 MB/h with a fleet of peers on a metered box (management, signal, relay, STUN); Yggdrasil has
  no management plane. RAM at 3 links: ng 1.4-1.8 MiB, go 6.9-8.2 MiB.

- *Round 4, which priority knob:* the cgroup weight, not nice (nice acts only inside the task's own
  cgroup). At `CPUWeight=10000` Yggdrasil-ng beat NetBird at idle (p99 4-7 against 8 ms), matched it
  under load at the median and p95 (10-12 / 17.5-27.5 ms against 7-8 / 19-22), and carried about
  2.5x the throughput (2.85-3.23 / 3.16-3.64 Gbit/s) at under half the host CPU per GB, over four
  interleaved runs. Its p99 under load stays inconsistent (26-146 ms).
- *Slow links, the counterweight:* over a 10-40 Mbit/s home uplink, Yggdrasil-ng's median under load
  was 700-1050 ms in every variant, against 116 ms for NetBird and the raw path; over Wi-Fi 42
  against 7.6 ms. Likely cause: the outer TCP peer link's kernel send buffer (4 MiB, unsent bytes
  unlimited) holds seconds of data at uplink speed, so the inner flows never see a drop. The
  `TCP_NOTSENT_LOWAT` patch targets exactly that; on the fast link it drained in milliseconds and
  showed no effect. Under test on the slow links.
- *Failover between two paths to one node (2026-11-23, production mesh, first evidence for the exit criterion on
  failover):* srv reaches the observability relay directly through the provider's HTTPS front (a WebSocket peer link, path B) and,
  in the tree, over a Frankfurt hub (path A). With the front blocked on srv for a few seconds (TCP reset on port 443, a
  tagged test rule, removed afterwards), the link was reported down at once, the relay was unreachable for 10.6 s, then
  reachable over A (20 pings: 105 ms average, 47 ms minimum, 299 ms maximum; B before: 129 ms average). After the rule was removed the
  front link carried traffic again 16.2 s later. Only ping reachability was measured: no TCP flow was running, so the effect on a
  long-lived flow is not measured. (The home line was loaded and jittery during the run.)
- *Redial backoff and start order (2026-11-24, production mesh):* the default maximum wait between two dials of a peer that
  is down is 4096 s (68 min); the waits double from 2 s. Eight rootless box accounts that started before the hubs allowed their keys sat in
  that backoff until their units were restarted by hand. Decision: `?maxbackoff=30s` on every peer URI of the mesh (generated from one registry
  value, with a test that every URI carries it; the cost is one dial every 30 s while a peer is down), and the rollout order (key in the
  registry, hubs allow it, then the box is rolled out for good) asserted by the playbook from the registry. The quick retry of 100 ms
  applies only to a link that dropped while its peer stayed up. A reset of the relay's three hub links after 805-980 s was the hubs' own
  staggered deploy restarts (down 2-12 s), not a fault.
- *The tree root must be a hub (2026-11-24):* the root of Yggdrasil's spanning tree is the node with the lowest public key. When eight
  box accounts joined, one of them (key 0462…) became the root. Decision: the three hubs get mined keys (first 16 bits below 0x0010, a few thousand
  generations, seconds), every other node's key is generated at or above 0x0100 (module options `keyAtLeast`/`keyBelow`, applied when the key is
  generated, a warning at start for an existing key outside the range; the box role does the same; a registry test enforces both). Rolled in two
  phases (two hubs, then the third) so that no pin was left without a reachable hub. Traps: ng bans an address for 900 s after three failed
  "key not allowed" attempts (hub-hub links were down ~15 min after the swap), and a node's own key is not part of its generated config, so a
  key swap needs the identity installed and the unit restarted by hand.

**Candidates:**

- Yggdrasil-go 0.5.15 over TCP/TLS and QUIC;
- Yggdrasil-ng 0.3.2: Rust, CKR back (works), no QUIC or multicast yet, no
  interop with yggdrasil-go;
- yggdrasil-jumper 0.4.2;
- Nebula (out after round 2: about 0.5 Gbit/s even tuned): certificate groups drive its firewall, lighthouses for discovery
  and hole punching, `unsafe_routes`, an iOS app;
- EasyTier: the nixpkgs build needs glibc 2.39; a static build is needed
  for old-glibc boxes.

Skipped: ZeroTier (licence, throughput) and Reticulum (a non-IP stack for
kbit radio links).

**Method sketch:** the same harness on every candidate and on real pairs
(same datacenter, home NAT to datacenter over a congested line, a roaming
laptop): iperf3 with 1 and 4 streams, ping p50/p95/p99, retransmits, CPU per
GB (per process via its cgroup; softirq for kernel WireGuard, on non-container
hosts only), RSS idle, under a telemetry trickle and under bulk, and idle
egress per hour, which decides as much as RAM on metered boxes. NetBird is
also measured at MTU 1420 on a test pair. Each proof covers subnet routing
(Yggdrasil-ng CKR, else 4via6), hole punching (the jumper on a real NAT pair)
and Nebula's `unsafe_routes`. All test-only: transient units, test keys,
removed afterwards.

**Status:** open. Measured on one same-datacenter pair. Yggdrasil-ng leads; its latency tail is
explained (CPU priority). Still open: hole punching through a real NAT, the TUN-less mode (PR #43), a lossy home line, idle traffic with many peers, and a
long soak run. When it closes, the finding goes to
`../studies/`, and the chosen overlay becomes a provider next to
`netbird-provider` (or NetBird gets its tuning).
