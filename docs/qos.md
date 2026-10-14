# nixnet.qos -- traffic classes on a shared uplink

One uplink carries etcd, database replication, block replication, application traffic and
backups. Queues form at the narrowest point on the path, and on a VPS that point is the provider's
per-VM rate limit: a FIFO or a policer the node cannot see into and cannot reorder. Behind a deep
FIFO a backup adds hundreds of milliseconds to every etcd round trip; behind a policer (the case
observed on a test VPS: 4.8 Gbit/s sustained, with retransmits in the hundreds of
thousands once the limit is exceeded) it drops packets at random, critical ones included.
`nixnet.qos` moves the queue onto the node, by shaping a little below the real rate, and orders it
by declared class.

```nix
{
  imports = [ inputs.nixnet.nixosModules.qos ];

  nixnet.qos = {
    enable = true;
    uplink = "ens18";
    rate = 4750; # Mbit/s -- MEASURED, no default (see "Measuring the rate")
    classes.bulk.match = [ { protocol = "tcp"; dport = [ 873 ]; } ];
    tunnels.cilium_vxlan.vxlanPort = 8472;  # label inner packets; with IPsec also read them at the uplink
    tunnels.cilium_wg0.rate = 3000;   # WireGuard clears it: shape the inner packets instead
  };

  # A backup service says what it is by where it lives:
  systemd.services.zfs-send.serviceConfig.Slice = "nixnet-qos-bulk.slice";
}
```

## The model

Every packet leaving a shaped device belongs to exactly one **class**. Classes are ranked by
`priority` (1 is served first) and carry a guaranteed `share` of the rate, which any class may
exceed by borrowing idle capacity. The five fleet defaults:

| Class | Priority | Share | DSCP | Claimed by default |
|---|---|---|---|---|
| control | 1 | 10 % | CS6 | etcd 2379/2380, Kubernetes API 6443, k3s supervisor 9345 |
| database | 2 | 30 % | AF21 | Postgres 5432 |
| drbd | 3 | 25 % | AF22 | DRBD 7788-7999 |
| app | 4 | 25 % | CS0 | everything else (the default class) |
| bulk | 5 | 10 % | LE | `nixnet-qos-bulk.slice` and whatever the host declares |

The class travels to the scheduler in `skb->priority` (major = the root handle `1:`, minor = the
class). HTB resolves that to a class and CAKE to a tin without any filter. DSCP is a second,
separate stamp for the next hop; **it never drives local scheduling**, so a service cannot promote
itself by setting a TOS byte, and `dscp.trustIncoming = false` (the default) resets the DSCP of
unclassified traffic to the default class's code point.

## Decisions

### Which qdisc

| | CAKE (diffserv8) | HTB + fq_codel leaves | fq_codel + prio bands | Cilium bandwidth manager (EDT + fq) |
|---|---|---|---|---|
| Classes | 8 tins, fixed thresholds (tin n gets (7/8)^(7-n) of the rate), priority by tin index | any number, numeric guarantees, strict priority between borrowers | strict bands, no guarantees: a busy band starves the rest | none: it rate-limits pods; fq has 3 bands keyed on `skb->priority` |
| Shaper | built in | built in | none (needs tbf underneath) | per-pod egress limits only |
| Flow fairness and AQM | per-flow and per-host, ack-filter | per-flow in each leaf, CoDel | per-flow in each band | per-flow pacing, no AQM |
| CPU at 4.56 Gbit/s, 4 TCP streams, 4-vCPU Zen 5 guest (measured) | **70 % of the machine and only 3.7 Gbit/s** with its default GSO splitting; 12 % and 4.35 Gbit/s with `no-split-gso` | **12 %, 4.36 Gbit/s** | not measured | not applicable |
| CPU at 1 Gbit/s (measured) | 20 % | 7 % | | |
| Declarative | little to tune | everything is a number | little | pod annotations |
| Verdict | small nodes and rates below a few hundred Mbit/s (splits GSO there); `no-split-gso` is added automatically from 520 Mbit/s | **the default for big uplinks** | rejected: starvation | **not a QoS-class tool; it re-installs fq at every agent start** |

The cost rows were measured inside two network namespaces joined by a veth pair on a test node, so
no packet touched the uplink or the CNI: `iperf3 -P 4` for 15 s with the shaper on the sending
veth. Without any shaper the same pair moved 256 Gbit/s and used 98 % of the machine, so the
figures above are the qdisc's own cost. CAKE's splitting of GSO frames is what makes it expensive:
at these rates a whole 64 KiB frame takes about 0.1 ms on the wire, so splitting buys no latency.

`engine = "htb"` is the default; `engine = "cake"` is one option away. The VM tests (QOS-1, QOS-2)
run both against the same bloated bottleneck.

### Cilium's bandwidth manager and the root qdisc

Cilium's bandwidth manager (`enable-bandwidth-manager`) sets the root qdisc of every native device
to `mq`, or, on a single-queue device, `fq`: `QdiscReplace` to noqueue, then to mq, with an fq root
as the fallback. It does this from a statedb reconciler registered with no refresh interval, so it
acts when the agent (re)starts and when the device's row in its devices table changes, **not on a
timer**. Observed on a test node: the agent log reads `Setting qdisc ... qdisc=fq device=ens18` at
every agent start, and nothing in between.

There is exactly one root qdisc per device, so a shaped uplink and the bandwidth manager cannot
both own it. In practice they take turns: the shaper holds the device until the next agent restart
or device change, which puts `fq` back; the module's drift timer (QOS-6) then re-applies within
`reconcile.interval` and logs `no longer ours`. Each swap is a short, visible disturbance, and the
bandwidth manager's own features (pod `egress-bandwidth` limits, EDT pacing for BBR in pods) stop
working while the shaper is in place. Hence:

- **With IPsec transparent encryption the conflict disappears:** the agent logs `The bandwidth
  manager cannot be used with IPSec. Disabling the bandwidth manager.` at start and leaves the
  root qdisc alone (observed: an idle HTB root on a test node survived an agent restart in that mode,
  while the same node's root was reset to `fq` by a restart with the manager active). The conflict
  exists for plain VXLAN, native routing and WireGuard datapaths.
- Leave `bandwidthManager.enabled = false` on shaped nodes unless pods use the
  `egress-bandwidth` annotation. The bandwidth manager is also what writes `net.core.default_qdisc=fq`
  and, with its BBR option, `net.ipv4.tcp_congestion_control=bbr` at run time (they are in no
  sysctl file), so switching it off hands both back to the host's own configuration: declare
  `boot.kernel.sysctl."net.ipv4.tcp_congestion_control" = "bbr"` yourself if you want BBR on the
  node (BBR paces itself and needs no `fq`). BBR *inside pods* is a bandwidth-manager feature; check
  what the pod network namespaces inherit before relying on it.
- If it must stay on, the drift timer keeps the shaper restored after each agent restart (and
  you accept the swap), or give the uplink to Cilium and shape the tunnel devices only (`classes`
  still apply there).
- Cilium's tc/tcx programs attach to `clsact`/tcx hooks, which live beside the root qdisc, not
  in it; a root HTB/CAKE does not disturb them.

### How a packet is classified

| Where the packet is visible | Mechanism |
|---|---|
| Locally generated, including every tunnel's outer packet | nftables `output` hook, own table `inet nixnet-qos`, never a ruleset flush. Ports, prefixes, mark, **cgroup/slice** |
| Merely forwarded by this host | nftables `forward` hook, header rules only |
| Redirected straight into a tunnel device by an eBPF datapath (pod traffic) | **never reaches netfilter**: tc `flower` filters on the tunnel device see the inner packet (`tunnels.<dev>`) |
| A VXLAN packet that an eBPF datapath re-injects through an ingress redirect to be encrypted (Cilium IPsec), then forwarded | the label is **gone** (see below); nftables `forward` hook, reading the header of the packet INSIDE the VXLAN packet (`tunnels.<dev>.vxlanPort`) |

The socket expression (cgroup) is valid in `output` but not `forward`/`postrouting`; the kernel
refuses the whole table if a cgroup rule is reachable from a forward chain, so the module keeps
two chains. A packet that already carries one of the module's class ids (an application using
`SO_PRIORITY`, or the outer pass of a tunnel that preserves the priority) is left alone.

Two ways to treat a tunnel device, chosen by whether the tunnel keeps `skb->priority`:

| `tunnels.<dev>.rate` | What the module installs | Use for |
|---|---|---|
| `null` (label) | a pass-through `prio` root qdisc that only holds flower filters setting `skb->priority` on the inner packet; no rate | VXLAN, IPsec: the class rides to the uplink, which queues the encapsulated packet by its inner class, and stamps the outer DSCP from it |
| a number (shape) | a root qdisc on the device at that rate, same classes, and the same priority label | WireGuard: the class cannot reach the uplink, so the classes are honoured before encryption |

The labels live in a qdisc and not in a `clsact` filter on purpose. A CNI that attaches tcx programs
to the tunnel device (Cilium does, on kernel 6.6 and newer) has them run first, and a tcx program
that returns `TC_ACT_OK` makes the kernel skip the legacy tc filters of the same hook. Measured on
Cilium's VXLAN device: the device transmitted every pod packet and `clsact` filters matched none;
the same filters held by a `prio` qdisc matched the inner database packets. That proves tunnel
classification; arrival in an uplink class also depends on every later forwarding step.

**With Cilium's IPsec the label does not reach the uplink, and no sysctl brings it back.** Cilium's
`to-netdev` program, on the uplink's egress, marks each cleartext VXLAN packet, addresses it to
`cilium_net` and calls `bpf_redirect(cilium_net, BPF_F_INGRESS)`, so that the stack forwards and
encrypts it ([`ipsec.h`](https://github.com/cilium/cilium/blob/v1.20.2/bpf/lib/ipsec.h#L291-L303)).
The kernel injects a packet redirected to an ingress through `dev_forward_skb_nomtu`
([`filter.c`](https://github.com/torvalds/linux/blob/v6.18/net/core/filter.c#L2120-L2123)), and that
sets `skb->priority = 0`
([`netdevice.h`](https://github.com/torvalds/linux/blob/v6.18/include/linux/netdevice.h#L4319-L4334)).
The label put on the inner packet by the tunnel device is therefore gone before the packet is routed
again, and the uplink queues the ESP packet in the default class.
`net.ipv4.ip_forward_update_priority` is not involved: it acts later, in `ip_forward()`
([`ip_forward.c`](https://github.com/torvalds/linux/blob/v6.18/net/ipv4/ip_forward.c#L159-L160)),
on a priority that is already 0 (`QOS-7` measures the packet at `prerouting` of `cilium_net`, with
the sysctl at 1 and at 0). Declaring it as 0 changes all IPv4 forwarding of the host and fixes
nothing here.

What the uplink can still see is the packet INSIDE the VXLAN packet, because VXLAN does not encrypt
it and the encryption happens after the `forward` hook. `tunnels.<dev>.vxlanPort` makes that hook
classify packets to that UDP port by the header fields of the IPv4 packet they carry: protocol and
ports, with the same rules, order and `ports` semantics as for any other packet, one nft rule per
class rule with a counter that shows whether the path is in use. It reads only the layout it can
read with fixed offsets (an Ethernet frame holding an IPv4 packet with a 20 byte header); an inner
IPv6 packet, an inner packet with IP options and a rule naming `src`/`dst` hosts or sockets
(`cgroup`, `mark`) are not classified from inside and fall to the default class. A packet that
still carries a class (the path without IPsec, or any other tunnel) is left alone, so the option
changes nothing there.

`QOS-7` is the combined test. It builds the path socket, VXLAN device, uplink, a real eBPF program
doing Cilium's mark, address and `bpf_redirect(..., BPF_F_INGRESS)`, forwarding, an XFRM policy
selecting on the mark, ESP, and the HTB uplink, and observes the priority at every hop. It shows
that the label reaches the outer packet and is 0 after the redirect, with `ip_forward_update_priority`
at 1 and at 0; that without `vxlanPort` the database and control classes land in the default class
on the uplink; and that with it each inner class lands in its own uplink class. It cannot
reproduce Cilium itself: its BPF programs, identities and marks, the metadata-mode `cilium_vxlan`
device and tcx attachment are replaced by a classic VXLAN device with a static peer and a
`cls_bpf` program; pods are replaced by local sockets. Live acceptance therefore still needs the
canary's own counters (the inner-header rules' counters and the uplink's database class).

### Encapsulated traffic (measured: QOS-4)

The fixture stamps an inner packet with DSCP 46, mark 0x55 and priority 7:a, sends it through each
tunnel, and counts what the OUTER packet still carries at the uplink's postrouting hook:

These rows describe each encapsulation in isolation, without the ingress redirect that Cilium puts
between VXLAN and IPsec. That redirect clears the priority (see above, `QOS-7`).

| Tunnel | Outer DSCP | Outer mark | Outer `skb->priority` |
|---|---|---|---|
| VXLAN, `tos inherit` | kept | kept | kept |
| VXLAN, default | **lost** (0) | kept | kept |
| WireGuard | **lost** (ECN only, by design) | **lost** | **lost** (the receive and transmit paths reset the skb header block) |
| IPsec ESP, tunnel mode | kept | kept | kept |

Consequences:

1. **WireGuard hides the class from the uplink completely.** The uplink can only classify the
   encrypted stream by its outer 5-tuple. Inner classes must be honoured *before* encryption, on
   the tunnel device: `nixnet.qos.tunnels.<device>`. The outer UDP port is declared as an ordinary
   rule (it lands in `app` by default).
2. VXLAN carries the class in the priority and mark with no help, and the DSCP only if the device
   was created with `tos inherit`. A flow-based device driven by an eBPF program (Cilium's) takes
   the outer TOS from the program's tunnel key, so assume the DSCP is NOT copied there.
3. IPsec preserves the class during encryption. Whatever re-injects the packet before that, an
   ingress redirect in particular, can clear it: `QOS-7`.
4. Inner and outer queues must be sized against each other: the tunnel's `rate` is the uplink's
   shaped rate minus the encapsulation overhead (about 4 percent for WireGuard), so the inner queue,
   where the classes are honoured, is the one that fills.

### DSCP code points

| Class | Code point | Why |
|---|---|---|
| control | CS6 (48) | signalling that stops the cluster when it stalls; the same reason routing protocols use CS6 |
| database | AF21 (18) | RFC 4594 low-latency transactional data |
| drbd | AF22 (20) | transactional, higher drop precedence |
| app | CS0 (0) | best effort |
| bulk | LE (1) | RFC 8622 lower effort; also what CAKE puts in its background tin |

The code points are stamped on what netfilter sees, which includes the OUTER packet of a VXLAN
tunnel whose inner packets were labelled (VXLAN does not copy a DSCP by default, so this is how the
outer header gets one). They are not a promise that the provider honours them, and they are not the
scheduling key.

### Ingress

Egress-only is enough on a VPS uplink. The contended resource is the sender's queue; every fleet
node shapes its own egress, which is what protects its peers' ingress. Shaping ingress (IFB) can
only drop or delay packets that already crossed the provider's network, it cannot relieve an
upstream queue, it adds a redirect per packet, and the `clsact` ingress hook it needs is the one a
CNI's eBPF programs use. It is worth having only where the downstream link is the bottleneck and
is slower than the sender (a home line, a satellite link); that case is not implemented here.

### Measuring the rate

`rate` has no default. Measure the sustainable goodput to a peer in the same site with several
parallel streams, in both directions, at a quiet time, and write down the lowest figure you trust:

```sh
iperf3 -s                                  # on the peer
iperf3 -c <peer> -P 4 -t 30 && iperf3 -c <peer> -P 4 -t 30 -R
```

The shaper runs at `shaperPercent` (95) of that. Too high and the provider's FIFO fills again; too
low and capacity is wasted. Re-measure when the provider changes the plan.

### AQM timing and small nodes

`rttMs` (40) is the round trip the AQM is tuned for: the fq_codel interval (CAKE's `rtt`) with the
target at 5 percent of it. The kernel default (100 ms interval, 5 ms target) lets a standing queue
of several milliseconds build in the bulk class, and in the VM tests that standing queue is what
shows up as a long p99 for the critical flow behind the shaper. Raise `rttMs` for a path with a long
round trip.

An HTB class costs a few hundred bytes and an fq_codel leaf is bounded by `memoryLimit` (MiB, 8 by
default, 2 is plenty at 20 Mbit/s). Below roughly 500 Mbit/s one 64 KiB GSO frame would hold an
HTB class for many milliseconds, so the module lowers the device's `gso_max_size` automatically
(`gsoMaxSize`; 65536 disables); CAKE splits GSO packets itself and needs no help. On a 1 GB node
prefer `engine = "cake"` with `memoryLimit = 2`.

### Measured on a real 4.8 Gbit/s VPS link

Three machines of one class, one TCP flow set from A to B (`iperf3 -P 4`, 34 s), a request/response
probe against etcd on A (`etcdctl put`, 20 per second, client start-up included in every sample) and,
on the same link, a single-client pgbench against a Postgres pod across the VXLAN overlay. The rate
was first measured: 4.54 Gbit/s with one stream, 4.83 with four or eight, 4.81 in reverse, with
about 74 000 retransmits per 10 s once the limit is exceeded (a policer, not a deep FIFO).

| Shaper on A's uplink | etcd put p50 / p90 / p99 / max | Bulk goodput | Bulk retransmits |
|---|---|---|---|
| none (the host's fq root, BBR) | 19.4 / 24.7 / 34.2 / 96.9 ms | 4.82 Gbit/s | 285 486 |
| HTB + fq_codel at 4.56 Gbit/s | 19.0 / 26.0 / 34.3 / 42.7 ms | 4.26 Gbit/s | 5 499 |
| CAKE, `no-split-gso`, 4.56 Gbit/s | 17.7 / 21.3 / 28.9 / 35.2 ms | 4.33 Gbit/s | 4 829 |

An idle etcd answers in 15.8 / 22.3 / 31.5 ms in the same probe, so on this link, with fq and BBR
already isolating flows, saturating bulk costs the critical flow almost nothing. What the shaper
buys here is the tail (maximum 97 ms down to 35-43 ms), 98 percent fewer retransmits, and a
guarantee that does not depend on the critical flow being sparse. Its price is the headroom: 12
percent of the bulk goodput. An unresponsive UDP flood did not change the picture because a
four-vCPU sender cannot push iperf3 UDP past 3.8 Gbit/s, below the provider's limit. With the pod
probe, the database class's labelled VXLAN packets and 4.8 Gbit/s of host bulk, pgbench measured
0.96 ms average (p99 2.5 ms, max 213 ms) without the module and 0.91 ms (p99 2.6 ms, max 15 ms) with
it, and the uplink's database class carried the pod traffic.

## Limits

- DRBD multiplexes live writes and resync over one TCP connection per resource, so the network
  layer cannot separate them. Throttle the resync in DRBD (`c-max-rate`, the dynamic resync
  controller); the `drbd` class protects the connection as a whole.
- Pod traffic inside a tunnel is classified by ports and prefixes only. Pods cannot be recognised
  by service account or label at the qdisc.
- nftables `socket cgroupv2` resolves a path to a cgroup ID when the table loads, so the classify
  unit requires the class slices and a deleted-and-recreated cgroup needs a reload. Slices are long
  lived, which is why they are the recommended handle.
- One shaped uplink per host. A host with two uplinks needs two instances of the idea, not a list
  of devices sharing one rate.

## Where the evidence lives

`BEHAVIORS.md` ids `QOS-1` to `QOS-7`; the NixOS tests in `checks/vm/qos-*.nix` run on every
`nix flake check`. Each latency test boots a client, a router whose egress is a deliberately bloated
token bucket (the provider), and a server, and measures a request/response flow (one byte, 20 ms
apart, over an established connection) with and without the module under the same bulk load, in
the same run. A 20 Mbit/s bottleneck with a 400 ms FIFO, bulk = two iperf3 streams:

| Test | Without nixnet.qos p50 / p99 | With p50 / p90 / p99 | Bulk goodput |
|---|---|---|---|
| QOS-1 HTB | 346 ms / 481 ms | 0.8 / 4.1 / 44 ms | 18.0 -> 17.2 Mbit/s |
| QOS-2 CAKE (bulk by cgroup slice) | 280 ms / 401 ms | 1.2 / 2.7 / 38 ms | 18.3 -> 17.1 Mbit/s |
| QOS-3 WireGuard, inner flow, tunnel shaped | 362 ms / 961 ms | 1.5 / 7.8 / 34 ms | 16.7 -> 14.9 Mbit/s |
| QOS-3 VXLAN, label only, inner flow | 360 ms / 765 ms | 10 / 35 / 178 ms (builder load 57) | 16.5 -> 12.9 Mbit/s |

Read the medians, not the tails. The builder these ran on was shared and its load average was 40
to 57 during the runs, so p90 and p99 are statements about the builder: the same configuration
measured 3.8 to 77 ms at p99 across repeats. The medians were stable (HTB 0.6 to 0.9 ms, CAKE 0.9
to 3 ms) and 100 to 400 times below the baseline. The tests therefore assert ratios against the
baseline measured in the same run, never absolute tails.

What the repeats did show:

- **AQM parameters matter more than the engine.** With the kernel default fq_codel timing (5 ms
  target, 100 ms interval) the bulk class kept a standing queue and HTB's p99 for the critical flow
  was 23 to 72 ms in three repeats; with target 2 ms and interval 40 ms (`rttMs = 40`) it was 4.6,
  5.4 and 58 ms, and p90 stayed at 0.9 to 1.4 ms.
- **Classes beat AQM alone.** A single fq_codel behind the shaper, or CAKE `besteffort`, gives the
  critical flow p50 1.5 to 2.7 ms and p90 7 to 12 ms; the same machine with classes gives p50 0.6
  to 0.9 ms and p90 0.9 to 4 ms. The AQM does most of the work against the 400 ms FIFO; the classes
  buy a further order of magnitude at p90 and a guarantee that does not depend on the flow being
  sparse.
- **A pfifo for the control leaf is worse than fq_codel** (p90 7.3 ms against 2.9), because a
  burst of control traffic then queues behind itself.
