# nixnet.qos -- traffic classes on a shared uplink

One uplink carries etcd, database replication, block replication, application traffic and
backups. Queues form at the narrowest point on the path, and on a VPS that point is the provider's
per-VM rate limit: a deep FIFO the node cannot see into and cannot reorder. A backup then adds
hundreds of milliseconds to every etcd round trip. `nixnet.qos` moves the queue onto the node, by
shaping a little below the real rate, and orders it by declared class.

```nix
{
  imports = [ inputs.nixnet.nixosModules.qos ];

  nixnet.qos = {
    enable = true;
    uplink = "ens18";
    rate = 4750; # Mbit/s -- MEASURED, no default (see "Measuring the rate")
    classes.bulk.match = [ { protocol = "tcp"; dport = [ 873 ]; } ];
    tunnels.cilium_wg0.rate = 3000; # shape the inner packets of an overlay too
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
| Classes | 8 tins, fixed thresholds, priority by tin index | any number, numeric guarantees, strict priority between borrowers | strict bands, no guarantees: a busy band starves the rest | none: it rate-limits pods; fq has 3 bands keyed on `skb->priority` |
| Shaper | built in | built in | none (needs tbf underneath) | per-pod egress limits only |
| Flow fairness and AQM | per-flow and per-host, ack-filter | per-flow in each leaf, CoDel | per-flow in each band | per-flow pacing, no AQM |
| Cost at 4-5 Gbit/s | highest: splits every GSO packet, one lock | low: GSO packets are charged whole | low | low |
| Declarative | little to tune | everything is a number | little | pod annotations |
| Verdict | **small nodes and rates below a few hundred Mbit/s** | **the default for big uplinks** | rejected: starvation | **not a QoS-class tool; conflicts with the shaper** |

`engine = "htb"` is the default; `engine = "cake"` is one option away. The VM tests (QOS-1, QOS-2)
run both against the same bloated bottleneck.

### Cilium's bandwidth manager and the root qdisc

Cilium's bandwidth manager (`enable-bandwidth-manager`) reconciles the root qdisc of every native
device to `mq` (or, on a single-queue device, `fq`). If the root is anything else it replaces it.
There is exactly one root qdisc per device, so **a shaped uplink and the bandwidth manager cannot
both own it**: whichever reconciles last wins, and the loser's behaviour disappears silently.

- Leave `bandwidthManager.enabled = false` on shaped nodes unless pods use the
  `egress-bandwidth` annotation. The bandwidth manager is also what writes `net.core.default_qdisc=fq`
  and, with its BBR option, `net.ipv4.tcp_congestion_control=bbr` at run time (they are in no
  sysctl file), so switching it off hands both back to the host's own configuration: declare
  `boot.kernel.sysctl."net.ipv4.tcp_congestion_control" = "bbr"` yourself if you want BBR on the
  node (BBR paces itself and needs no `fq`). BBR *inside pods* is a bandwidth-manager feature; check
  what the pod network namespaces inherit before relying on it.
- If it must stay on, give the uplink to Cilium and shape the tunnel devices only
  (`classes` still apply there). The module's drift timer (QOS-6) notices a replaced root qdisc
  within `reconcile.interval` and logs `no longer ours`, so a fight is visible rather than silent.
- Cilium's tc/tcx programs attach to `clsact`/tcx hooks, which live beside the root qdisc, not
  in it; a root HTB/CAKE does not disturb them.

### How a packet is classified

| Where the packet is visible | Mechanism |
|---|---|
| Locally generated, including every tunnel's outer packet | nftables `output` hook, own table `inet nixnet-qos`, never a ruleset flush. Ports, prefixes, mark, **cgroup/slice** |
| Merely forwarded by this host | nftables `forward` hook, header rules only |
| Redirected straight into a tunnel device by an eBPF datapath (pod traffic) | **never reaches netfilter**: a qdisc on the tunnel device with tc `flower` filters sees the inner packet |

The socket expression (cgroup) is valid in `output` but not `forward`/`postrouting`; the kernel
refuses the whole table if a cgroup rule is reachable from a forward chain, so the module keeps
two chains.

### Encapsulated traffic (measured: QOS-4)

The fixture stamps an inner packet with DSCP 46, mark 0x55 and priority 7:a, sends it through each
tunnel, and counts what the OUTER packet still carries at the uplink's postrouting hook:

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
3. IPsec is the only datapath where the class survives encryption intact.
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

The code points are stamped on what netfilter sees. They are not a promise that the provider
honours them, and they are not the scheduling key.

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

### Small nodes

An HTB class costs a few hundred bytes and an fq_codel leaf is bounded by `memoryLimit` (MiB, 8 by
default, 2 is plenty at 20 Mbit/s). Below roughly 500 Mbit/s one 64 KiB GSO frame would hold an
HTB class for many milliseconds, so the module lowers the device's `gso_max_size` automatically
(`gsoMaxSize`); CAKE splits GSO packets itself and needs no help. On a 1 GB node prefer
`engine = "cake"` with `memoryLimit = 2`.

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

`BEHAVIORS.md` ids `QOS-1` to `QOS-6`; the NixOS tests in `checks/vm/qos-*.nix` run on every
`nix flake check`. Each latency test boots a client, a router whose egress is a deliberately bloated
token bucket (the provider), and a server, and measures a request/response flow's p99 with and
without the module under the same load.
