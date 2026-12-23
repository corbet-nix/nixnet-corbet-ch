# Yggdrasil-ng: a closed mesh next to another overlay

`nixnet.yggdrasilNg` (modules/yggdrasil-ng.nix) makes a host a node of a **closed**
Yggdrasil-ng mesh. It is dual stack by construction: the mesh carries only traffic
addressed to `200::/7`, so every existing route, resolver and overlay stays as it is.

## What the module declares

- The node daemon as a unit with its own TUN interface (`interface`, default `ygg`;
  `mtu`, default 65535), `CPUWeight=10000` and `YGG_NOTSENT_LOWAT=16384`.
- The node key: generated once at first start into the root-only `stateDir` (like an
  SSH host key), never in the Nix store. `${stateDir}/public` holds the public key and
  the node's mesh address for the operator to read (the address derives from the key).
- A closed mesh: `allowedPublicKeys` lists who may peer; there is no multicast discovery
  (`multicast_interfaces = []` must be a top-level key: a missing or misplaced setting
  means the default, all interfaces); the admin API listens on a unix socket in a root-only
  runtime directory (mode 0600), never on TCP.
- The inbound policy on the mesh interface: default deny, plus `access` entries (source
  mesh addresses, protocol, ports). With `nixnet.firewall` they become its `allow`
  rules; on the plain NixOS firewall they become source-filtered `ip6tables` rules.
  TCP (`tcp://`, `tls://`, `ws://`, `wss://`) and UDP (`quic://`) ports of each
  `listen` URI are opened on the active host firewall (`nixnet.firewall` when enabled,
  otherwise the NixOS firewall). On `system-manager`, the mock `networking.firewall`
  option is never written to.
- `routeMtu`: a lower MTU (and MSS) towards given peers, for peers behind a slow link.

## CKR gateway data plane

When `nixnet.yggdrasilNg.ckr.gateway.enable = true` (requiring `ckr.enable = true`
and the plain NixOS iptables firewall — not `nixnet.firewall` or `system-manager`),
the module renders `nixos-fw`, `nixos-fw-ygg-fwd`, and `nat` `nixos-fw-ygg-masq`
chains plus matching `extraStopCommands` teardown rules for each entry in
`ckr.gateway.clients`:

- `name` labels rule comments; `address` is admitted on input and may forward to
  each CIDR in `ranges` (with `RELATED,ESTABLISHED` return traffic).
- `masqueradeRanges` (asserted to be a subset of `ranges`) are masqueraded when
  egressing any interface other than `interface`.
- An optional `exitAddress` is blocked from reaching `exitExcluded` CIDRs and from
  routing back out the mesh interface, forwarded otherwise, masqueraded on egress,
  and protected against unsolicited inbound connections.
- Hosts manage `boot.kernel.sysctl."net.ipv4.ip_forward"` themselves.

## The package

Both `nixosModules.yggdrasil-ng` and `systemManagerModules.yggdrasil-ng` wire
`pkgs/yggdrasil-ng/package.nix` and `pkgs/cygg/package.nix` as the defaults for
`nixnet.yggdrasilNg.package` and `nixnet.yggdrasilNg.failover.package` (override
either option explicitly to use a different build).

`packages.yggdrasil-ng` is the released build of `cygg` (static, so it also runs on a host with
an old glibc and no Nix; `pkgs/yggdrasil-ng` fetches it by version and checksum). It is
upstream v0.3.2 at PR #43 (library mode: a userspace TCP/IP stack and the
`yggdrasil-proxy` binary, no TUN and no root) plus ten small patches, each an upstream
candidate (the patches and their notes are in `cygg`): `TCP_NOTSENT_LOWAT` on the peer sockets, an admin API
that reads a JSON value instead of one line (so yggdrasilctl and yggdrasil-jumper
work), an admin API that can listen on a unix socket, and the congestion control of the peer sockets by name (`tcpCongestion`, for
example bbr on a host whose default is cubic), and a 100 ms first redial after a
long-lived link drops, a listener of the userspace stack that no longer wedges on one half-open handshake, and four for speed: an allocator, `memcpy` and
`memmove` of its own in the static builds (musl's are slow), an aligned stack frame in the cipher, and packets that are sealed and opened in place.
The measurements are in the README of `cygg` ("Speed").

## What the measurements say (see experiments/009)

- Throughput on fast links is the highest of the overlays measured; CPU per GB is low;
  memory is a few MiB idle and about 10-17 MiB under load.
- Its weak spot is a slow or saturated uplink: the outer TCP link queues, so latency under
  load is several times that of a UDP tunnel. `TCP_NOTSENT_LOWAT` cuts that by about 40 %.
- A reverse proxy in front (WebSocket peering through an HTTPS front) can reset long-lived
  connections every few minutes; the fast redial makes each reset a short gap.
