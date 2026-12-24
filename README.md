# nixnet

`nixnet` is a NixOS and `system-manager` module set for declarative network
management. Its core is a resident daemon (`nixnetd`, the released binary of
`cnwk/` in `corbet-infra/chqt`) that health-checks several candidate transports, ranks them by
priority, damps winner changes with hysteresis, and publishes one winner:
remote peers into a managed block of `/etc/hosts`, local uplinks as kernel
route metrics. Providers such as `netbird-provider` contribute transports into
that same engine.

Beyond the failover engine the repository ships modules that own the underlying
network mechanisms themselves: an overlay client, a multi-peer mesh gateway,
NetBird group/access model reconciliation, Cloudflare Tunnel ingress, an
nftables host firewall, traffic shaping (`qos`), NetworkManager Wi-Fi profiles,
a private WireGuard transit, and a closed Yggdrasil-ng mesh.

It is one of the independent `nix*` repositories, each owning one concern
of a NixOS fleet. `nixnet` covers transport selection and network mechanisms;
it takes the published releases of `cnwk/` and `cygg/` in
`corbet-infra/chqt` (the daemon, the gateway failover agent and our
Yggdrasil-ng build) and `corbet-infra/chqz` (`dnsreconcile`);
nothing is compiled here.

## Flake outputs

| Output | Contents |
| --- | --- |
| `nixosModules.core` / `.default` | The peer/uplink engine (`modules/core.nix`), which also imports the firewall module. `.default` is `.core`. |
| `nixosModules.netbird-provider` | NetBird transport provider and reprovisioning. |
| `nixosModules.bpftune` | Opt-in wrapper around NixOS `services.bpftune`. |
| `nixosModules.qos` | Declarative traffic classes and shaping. |
| `nixosModules.cloudflared-provider` | Cloudflare Tunnel health watchdog. |
| `nixosModules.overlay` | NetBird overlay client / routing peer. |
| `nixosModules.mesh-gateway` | Multi-identity NetBird embed gateway. |
| `nixosModules.netbird-group-reconcile` | Peer-to-group membership reconciler. |
| `nixosModules.netbird-access-model` | Declared NetBird access model with a read-only audit. |
| `nixosModules.ingress` | Cloudflare Tunnel provisioning and DNS reconciliation. |
| `nixosModules.wireguard` | Authenticated private dual-stack WireGuard transit. |
| `nixosModules.yggdrasil-ng` | Closed Yggdrasil-ng mesh node. |
| `nixosModules.wireless` | Radios, Wi-Fi networks, route metrics and power policy. |
| `nixosModules.net-events` | Generic netlink event dispatcher wrapping a caller-supplied `netevents` binary. |
| `nixosModules.firewall-atomic-reload` | Atomic per-table reload of the NixOS iptables firewall via a caller-supplied `fwreload` package (NixOS-only; no-op on the nftables backend). |
| `systemManagerModules.core` / `.default` | The same core engine for `system-manager`. |
| `systemManagerModules.cloudflared-provider` | The cloudflared watchdog for `system-manager`. |
| `systemManagerModules.backend` | Native package-name catalogue for foreign distributions. |
| `systemManagerModules.wireguard` | The WireGuard transit for `system-manager`. |
| `systemManagerModules.wireless` | The wireless module for `system-manager` (its primary plane). |
| `systemManagerModules.yggdrasil-ng` | Closed Yggdrasil-ng mesh node for `system-manager` (with default release packages). |
| `systemManagerModules.net-events` | Generic netlink event dispatcher for `system-manager`. |
| `packages.nixnet` / `.default` | `nixnetd` and `nixnetctl`, the released binaries of `cnwk`. |
| `packages.cygg` | The gateway failover agent, the released binary of `cygg`. |
| `packages.yggdrasil-ng` | The patched Yggdrasil-ng mesh node and library-mode proxy, the released static binaries of `cygg`. |
| `packages.dnsreconcile` | Host-side Cloudflare DNS reconciler, the released static binary of `chqz`. |
| `packages.stunnel-image` | Minimal non-root OCI image for TLS tunnels (upstream stunnel + cacert). |
| `lib.svcProxyConfig` | A pure function that renders a split-horizon nginx config and CoreDNS zone. |
| `lib.stunnelImage` | A pure function that builds the minimal non-root stunnel OCI image. |
| `checks.<system>.stunnel-image` | Build-time check of the rendered stunnel OCI tarball (manifest, config, and layers). |
| `checks.<system>.net-events` | Build-time wrapper smoke check for `modules/net-events.nix` (executes both generated wrappers against a stub `netevents` under `env -i`). |
| `checks.<system>.*` | Eval-time checks and behaviour coverage; no virtual machine. |
| `lib.checkSets.on-demand` | The names of the tests that boot a machine. No CI job starts them; each is `legacyPackages.<system>.<name>`. |
| `formatter.<system>` | `nixfmt-rfc-style`. |

## Quickstart

```nix
{
  inputs.nixnet.url = "git+https://git.corbet.ch/corbet-nix/nixnet-corbet-ch.git";
}
# host configuration.nix:
{ config, inputs, ... }:
{
  imports = [ inputs.nixnet.nixosModules.default ];

  nixnet.enable = true;

  # A remote peer: LAN preferred, overlay supplied separately by netbird-provider.
  nixnet.peers.host-b = {
    hostnames = [ "host-b" ];
    transports = [
      {
        address = "192.0.2.20";      # TEST-NET-1 placeholder
        priority = 10;                # lower wins among healthy transports
        probe = {
          method = "tcp";
          port = 22;
          intervalMs = 2000;
          timeoutMs = 800;
          upThreshold = 2;
          downThreshold = 3;
        };
      }
    ];
    hysteresis.minHoldMs = 10000;
    onAllDown = "lastKnownGood";
    lastKnownGood.maxAgeSec = 900;
  };

  # Local dual uplink: wired preferred, wireless fallback.
  nixnet.uplinks.internet = {
    transports = [
      {
        interface = "wired0";
        priority = 10;
        probe = { method = "tcp"; target = "192.0.2.53"; port = 443; };
      }
      {
        interface = "wireless0";
        priority = 50;
        probe = { method = "icmp"; target = "192.0.2.53"; bindToInterface = true; };
      }
    ];
    hysteresis.minHoldMs = 15000;
    publish = { routeMetric = true; metricBase = 100; metricStep = 50; };
  };
}
```

Then optionally add the provider that contributes an overlay transport to the
same peer:

```nix
imports = [ inputs.nixnet.nixosModules.netbird-provider ];

nixnet.netbird = {
  enable = true;
  managementUrl = "https://mesh.example.org";
  setupKeyFile = config.sops.secrets."nixnet-netbird-setup-key".path;
  peers.host-b.priority = 50;
  reprovision = {
    enable = true;
    checkIntervalSec = 60;
    minReprovisionIntervalSec = 300;
    driftFailureThreshold = 3;
  };
};
```

The rendered config lives at `/etc/nixnet/config.json`; `nixnetd` reads it and
updates the hosts file named by `nixnet.daemon.hostsFile` or the route metrics
declared by each uplink.

## How the engine fits together

`nixnet.peers` and `nixnet.uplinks` share one transport schema. Each transport
carries an address or interface, a priority (lower wins), and a probe. Every
tick the daemon asks whether what is live differs from what is published; a
winner change is held for the group's `hysteresis.minHoldMs` unless the current
winner itself has failed.

- Peers publish the winning address into the managed `# BEGIN nixnet` /
  `# END nixnet` block of `nixnet.daemon.hostsFile`. With
  `onAllDown = "lastKnownGood"` the last confirmed address is retained, bounded
  by `lastKnownGood.maxAgeSec`; with `"unpublish"` the entry is removed so NSS
  falls through to the next source.
- Uplinks publish ordered route metrics with `ip route replace`. Every uplink
  transport must set `interface`, and must set `probe.target` unless its probe
  method is `exec`.

Providers never contain core logic. They add list entries to the same
`nixnet.peers.<name>.transports` option through ordinary module merging; see
`docs/providers.md`.

## Options reference

### `nixnet` (`modules/core.nix`)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixnet.enable` | boolean | `false` | Enable the peer/uplink daemon and its publications. |
| `nixnet.package` | package | the released `cnwk` binaries (`pkgs/nixnet`) | The `nixnetd`/`nixnetctl` package; override only to pin or patch. |
| `nixnet.daemon.stateDir` | path | `/var/lib/nixnet` | Persistent daemon state; must live under `/var/lib`. |
| `nixnet.daemon.runtimeDir` | string | `nixnet` | Runtime directory name under `/run`. |
| `nixnet.daemon.hostsFile` | path | `/var/lib/nixnet-hosts/hosts` | File holding the live `/etc/hosts` content. |
| `nixnet.daemon.defaultProbe.intervalMs` | positive integer | `3000` | Default probe interval for transports that do not set their own. |
| `nixnet.daemon.defaultProbe.timeoutMs` | positive integer | `800` | Default probe timeout. |
| `nixnet.daemon.defaultProbe.upThreshold` | positive integer | `2` | Default consecutive successes before a transport is healthy. |
| `nixnet.daemon.defaultProbe.downThreshold` | positive integer | `3` | Default consecutive failures before a transport is unhealthy. |
| `nixnet.peers` | attribute set of peer submodules | `{ }` | Remote hosts reachable over one or more transports. |
| `nixnet.uplinks` | attribute set of uplink submodules | `{ }` | Local egress choices published as route metrics. |
| `nixnet.interfaces` | attribute set of interface submodules | `{ }` | This host's own NIC inventory (MAC and declared addresses). |

#### `nixnet.peers.<name>`

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `hostnames` | list of strings | required | Names to publish, e.g. `[ "host-b" ]`. |
| `transports` | list of transport submodules | `[ ]` | Candidate transports for this peer. |
| `hysteresis.minHoldMs` | positive integer | `10000` | Minimum time between winner changes, unless the winner fails. |
| `onAllDown` | `lastKnownGood` or `unpublish` | `lastKnownGood` | What to publish when every transport is down. |
| `lastKnownGood.maxAgeSec` | null or positive integer | `null` | Maximum age of a retained last-known-good address; `null` is unbounded and warns at eval time. |

#### `nixnet.uplinks.<name>`

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `transports` | list of transport submodules | `[ ]` | Candidate transports; every entry must set `interface`. |
| `hysteresis.minHoldMs` | positive integer | `15000` | Minimum time between winner changes. |
| `publish.routeMetric` | boolean | `true` | Publish the winner as a route metric. |
| `publish.metricBase` | unsigned integer | `100` | Metric assigned to the current winner. |
| `publish.metricStep` | positive integer | `10` | Metric spacing for non-winners in rank order. |

#### Transport submodule (shared by peers and uplinks)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `id` | null or string | `null` | Stable persisted-state identity; derived deterministically when null. |
| `address` | null or string | `null` | Concrete reachable address; required for peers unless supplied dynamically. |
| `interface` | null or string | `null` | Local egress interface; required for uplinks, optional for peers. |
| `priority` | integer | required | Lower number wins among healthy candidates. |
| `gatewayPriority` | attribute set of integers | `{ }` | Maps an IPv4 default-gateway MAC to a replacement priority for this transport. |
| `providerId` | null or string | `null` | Observability tag only, e.g. `"netbird"`. |
| `probe.method` | `tcp`, `icmp`, `http`, or `exec` | `tcp` | Health-check method. |
| `probe.target` | null or string | `address` for peers, otherwise `null` | What is actually probed. |
| `probe.port` | null or port | `22` | TCP/HTTP probe port. |
| `probe.path` | string | `/` | HTTP probe path. |
| `probe.bindToInterface` | boolean | `false` | Bind the probe socket to `interface` with `SO_BINDTODEVICE` (needs `CAP_NET_RAW`). |
| `probe.intervalMs` | positive integer | `daemon.defaultProbe.intervalMs` | Probe interval. |
| `probe.timeoutMs` | positive integer | `daemon.defaultProbe.timeoutMs` | Probe timeout. |
| `probe.upThreshold` | positive integer | `daemon.defaultProbe.upThreshold` | Successes needed to become healthy. |
| `probe.downThreshold` | positive integer | `daemon.defaultProbe.downThreshold` | Failures needed to become unhealthy. |
| `probe.exec` | null or string | `null` | Full command line used when `probe.method = "exec"`. |

#### `nixnet.interfaces.<name>`

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `mac` | null or string | `null` | Hardware MAC; checked as six colon-separated hex octets when set. |
| `addresses` | attribute set of strings | `{ }` | Address inventory keyed by role, e.g. `{ lan = "192.0.2.10"; }`. |
| `addressing.v4` | null, `static`, `dhcp`, `none`, or `unmanaged` | `null` | How this interface obtains IPv4; `null` means "not stated". |
| `addressing.v6` | null, `static`, `dhcp`, `slaac`, `none`, or `unmanaged` | `null` | How this interface obtains IPv6; `null` means "not stated". |

### `nixnet.firewall` (`modules/firewall.nix`, imported by core)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixnet.firewall.enable` | boolean | `false` | Apply a default-deny nftables input chain; when off, the unit asserts nixnet's table is absent. |
| `nixnet.firewall.table` | string | `"nixnet"` | The one `inet` table this module owns. |
| `nixnet.firewall.management.interfaces` | list of strings | `[ ]` | Interfaces that always keep the management port open. |
| `nixnet.firewall.management.port` | port | `22` | Management port held open on those interfaces. |
| `nixnet.firewall.management.rateLimitNew` | null or string | `null` | nftables `limit rate` expression applied to new management connections. |
| `nixnet.firewall.trustedInterfaces` | list of strings | `[ ]` | Interfaces where all inbound traffic is accepted. |
| `nixnet.firewall.allow` | list of rule submodules | `[ ]` | Accept rules, evaluated in declaration order after derived rules. |
| `nixnet.firewall.silentDrops` | list of `{ match; comment; }` | `[ ]` | Traffic dropped without logging. |
| `nixnet.firewall.forward.enable` | boolean | `false` | Create a drop-policy forward chain. |
| `nixnet.firewall.forward.rules` | list of rule submodules | `[ ]` | Forward-chain accepts; only meaningful with `forward.enable`. |
| `nixnet.firewall.forward.trustedInterfacePairs` | list of `{ ingress; egress; }` | `[ ]` | Interface pairs allowed to forward every protocol (for authenticated transit). |
| `nixnet.firewall.overlayConfinement.network` | null or string | `null` | The overlay's own `/24`, used to derive confinement CIDRs from a declared band. |
| `nixnet.firewall.overlayConfinement.band` | null or string | `null` | Band name to derive from; falls back to `netbirdGroupReconcile.excludeFromCatchAll.forBand`. |
| `nixnet.firewall.overlayConfinement.ranges` | list of strings, read-only | derived | CIDRs derived from the confined band. |
| `nixnet.firewall.autoRevert.enable` | boolean | `true` | Dead-man switch: snapshot and restore unless confirmed. |
| `nixnet.firewall.autoRevert.seconds` | integer | `120` | Confirmation window before restoring the snapshot. |
| `nixnet.firewall.reconcile.enable` | boolean | `true` | Periodically verify the declared ruleset is loaded and repair it if not. |
| `nixnet.firewall.reconcile.intervalSec` | positive integer | `60` | Seconds between reconcile checks. |
| `nixnet.firewall.metricsFile` | null or string | `/var/lib/nixnet-firewall/metrics.prom` | Prometheus textfile-collector output path, or `null`. |
| `nixnet.firewall.tooling` | list of tool names | `[ "nft" ]` | Inspection tools installed on the host. |
| `nixnet.firewall.ruleset` | lines, read-only | rendered | The exact nftables text the unit loads. |

#### Firewall rule submodule

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `protocol` | `tcp` or `udp` | `tcp` | Transport protocol matched. |
| `ports` | list of ports | `[ ]` | Discrete destination ports. |
| `portRanges` | list of `{ from; to; }` | `[ ]` | Destination port ranges, mixed freely with `ports`. |
| `sourcesV4` | list of strings | `[ ]` | IPv4 source prefixes; empty means any. |
| `sourcesV6` | list of strings | `[ ]` | IPv6 source prefixes; empty means any. |
| `interface` | null or string | `null` | Restrict to one declared inbound interface. |
| `comment` | string | `""` | Comment rendered into the ruleset. |

### `nixnet.backend` (`modules/backend.nix`, system-manager only)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixnet.backend.enable` | boolean | `false` | Enable publishing native package names. |
| `nixnet.backend.netbird.enable` | boolean | `false` | Select the native NetBird client. |
| `nixnet.backend.netbird.ui.enable` | boolean | `false` | Select the NetBird tray companion. |
| `nixnet.backend.cloudflared.enable` | boolean | `false` | Select the native cloudflared client. |
| `nixnet.backend.networkManager.enable` | boolean | `false` | Select NetworkManager with wpa_supplicant. |
| `nixnet.backend.networkManager.applet.enable` | boolean | `false` | Select `nm-applet`. |
| `nixnet.backend.modemManager.enable` | boolean | `false` | Select ModemManager. |
| `nixnet.backend.bluez.enable` | boolean | `false` | Select BlueZ and `bluez-utils`. |
| `nixnet.backend.bluez.obex.enable` | boolean | `false` | Select the OBEX transfer backend. |
| `nixnet.backend.bluez.hid2hci.enable` | boolean | `false` | Select `bluez-hid2hci`. |
| `nixnet.backend.bpftune.enable` | boolean | `false` | Select bpftune. |
| `nixnet.backend.selection` | list of strings, read-only | selected names | Catalogue keys selected before delivery resolution. |
| `nixnet.backend.archPackages` | list of strings, read-only | resolved | Official-repository package names. |
| `nixnet.backend.aurPackages` | list of strings, read-only | resolved | AUR package names, kept separate from `archPackages`. |

### `nixnet.bpftune` (`modules/bpftune.nix`)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixnet.bpftune.enable` | boolean | `false` | Enable NixOS `services.bpftune`. |

### `nixnet.cloudflared` (`modules/cloudflared-provider.nix`)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixnet.cloudflared.enable` | boolean | `false` | Enable the tunnel health watchdog. |
| `nixnet.cloudflared.tunnelUnit` | string | required | Bare unit name to probe and restart (no `.service`, no `/`). |
| `nixnet.cloudflared.metricsAddr` | string | `"127.0.0.1:20241"` | `host:port` of cloudflared's `/ready` metrics endpoint. |
| `nixnet.cloudflared.checkIntervalSec` | positive integer | `60` | Health-probe interval. |
| `nixnet.cloudflared.driftFailureThreshold` | positive integer | `3` | Consecutive drift-shaped failures before a restart. |
| `nixnet.cloudflared.minRestartIntervalSec` | positive integer | `300` | Minimum time between restarts. |

### `nixnet.ingress` (`modules/ingress.nix`)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixnet.ingress.enable` | boolean | `false` | Provision a Cloudflare Tunnel through `services.cloudflared`. |
| `nixnet.ingress.tunnelId` | string | required | Cloudflare Tunnel UUID. |
| `nixnet.ingress.credentialsFile` | path | `/run/secrets/cloudflared-credentials.json` | Tunnel credentials JSON. |
| `nixnet.ingress.ingress` | list of ingress rules | `[ ]` | Public hostname to local service mappings. |
| `nixnet.ingress.edgeIpVersion` | `4`, `6`, or `auto` | `auto` | Cloudflare edge IP version. |
| `nixnet.ingress.transportProtocol` | `quic`, `http2`, or `auto` | `auto` | Tunnel transport protocol. |
| `nixnet.ingress.dnsReconcile.enable` | boolean | `false` | UPSERT DNS records for ingress hostnames. |
| `nixnet.ingress.dnsReconcile.package` | package | `pkgs.callPackage ./pkgs/dnsreconcile/package.nix { }` (via `nixosModules.ingress`) | The released `dnsreconcile` binary from `corbet-infra/chqz` (never compiled here). |
| `nixnet.ingress.dnsReconcile.apiTokenFile` | path | `/run/secrets/cloudflared-cf-api-token` | Cloudflare DNS-edit API token file. |
| `nixnet.ingress.dnsReconcile.zone` | string | required when enabled | Cloudflare zone for the records. |
| `nixnet.ingress.dnsReconcile.onCalendar` | string | `*:0/15` | systemd `OnCalendar` for the reconcile timer. |
| `nixnet.ingress.dnsReconcile.foreignTunnels` | list of strings | `[ ]` | CNAME targets owned elsewhere; records pointing at them are left alone. |
| `nixnet.ingress.dnsReconcile.mgmtRecords` | attribute set of strings | `{ }` | Internal hostname to internal IP, UPSERTed as proxied=false A-records. |

`nixnet-ingress-dns-reconcile` runs the released `dnsreconcile` binary from
`corbet-infra/chqz` (never compiled here).

`nixnet.ingress.ingress[].hostname` (string, required),
`nixnet.ingress.ingress[].service` (string, required), and
`nixnet.ingress.ingress[].path` (null or string, default `null`).

### `nixnet.meshGateway` (`modules/mesh-gateway.nix`)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixnet.meshGateway.enable` | boolean | `false` | Run the multi-identity embed gateway. |
| `nixnet.meshGateway.package` | package | required | The embed-client binary that reads the rendered config. |
| `nixnet.meshGateway.managementUrl` | string | required | NetBird management URL. |
| `nixnet.meshGateway.apiUrl` | string | required | NetBird API base used to pin overlay addresses. |
| `nixnet.meshGateway.ageKeyFile` | path | required | age key that decrypts the two sealed secrets. |
| `nixnet.meshGateway.setupKeySecret` | path | required | sops-encrypted reusable setup key. |
| `nixnet.meshGateway.apiTokenSecret` | path | required | sops-encrypted API token. |
| `nixnet.meshGateway.setupKeyRuntimeFile` | path | `/run/secrets/nixnet-mesh-gateway-setupkey` | Where the unsealed setup key is written. |
| `nixnet.meshGateway.apiTokenRuntimeFile` | path | `/run/secrets/nixnet-mesh-gateway-apitoken` | Where the unsealed API token is written. |
| `nixnet.meshGateway.stateDir` | path | `/var/lib/nixnet-mesh-gateway` | Per-peer embed identities. |
| `nixnet.meshGateway.peers` | attribute set of peer submodules | `{ }` | One overlay identity per entry. |

`nixnet.meshGateway.peers.<name>.ip` (string, required) and
`nixnet.meshGateway.peers.<name>.forwards` (list, default `[ ]`) of
`{ proto; listenPort; dial; }`, where
`nixnet.meshGateway.peers.<name>.forwards[].proto` is `tcp`/`udp` (default
`tcp`), `.listenPort` is required, and `.dial` is required.

### `nixnet.netbird` (`modules/netbird-provider.nix`)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixnet.netbird.enable` | boolean | `false` | Enable the provider; requires `nixnet.enable`. |
| `nixnet.netbird.managementUrl` | string | required | NetBird management URL. |
| `nixnet.netbird.setupKeyFile` | path | required | Reusable, non-interactive setup key file. |
| `nixnet.netbird.hostnameOverride` | null or string | `null` | Peer hostname; defaults to `networking.hostName`. |
| `nixnet.netbird.peers` | attribute set of peer submodules | `{ }` | Existing `nixnet.peers.<name>` entries to add an overlay transport to. |
| `nixnet.netbird.reprovision.enable` | boolean | `true` | Enable the drift check and reprovision timer/path units. |
| `nixnet.netbird.reprovision.checkIntervalSec` | positive integer | `60` | Periodic drift-check interval. |
| `nixnet.netbird.reprovision.minReprovisionIntervalSec` | positive integer | `300` | Rate limit between `netbird up` attempts. |
| `nixnet.netbird.reprovision.driftFailureThreshold` | positive integer | `3` | Consecutive drift failures before the reactive trigger fires. |
| `nixnet.netbird.reprovision.connectTimeoutSec` | positive integer | `30` | Bound for post-enroll status polling. |

`nixnet.netbird.peers.<name>.priority` (integer, required),
`nixnet.netbird.peers.<name>.staticOverlayAddress` (null or string, default
`null`), and `nixnet.netbird.peers.<name>.probe.port` (port, default `22`).

### `nixnet.overlay` (`modules/overlay.nix`)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixnet.overlay.enable` | boolean | `false` | Make this host a NetBird overlay client. |
| `nixnet.overlay.managementUrl` | string | required | NetBird management URL. |
| `nixnet.overlay.hostname` | string | required | NetBird peer name to enroll as. |
| `nixnet.overlay.setupKeyFile` | path | required | Setup key used for headless enrollment. |
| `nixnet.overlay.advertiseRoutes` | list of strings | `[ ]` | LAN CIDRs this peer routes into the overlay. |
| `nixnet.overlay.confineExternalRanges` | list of strings | `[ ]` | Untrusted overlay source CIDRs confined away from the LAN. |
| `nixnet.overlay.confineExternalAllow` | list of strings | `[ ]` | LAN hosts the confined ranges may still reach. |
| `nixnet.overlay.legacyChains` | list of strings | `[ ]` | iptables `raw` chains to remove on every apply. |
| `nixnet.overlay.ruleset` | lines, read-only | rendered | The exact nftables text this module loads. |
| `nixnet.overlay.overlayInterface` | string | `"wt0"` | NetBird tunnel interface name. |
| `nixnet.overlay.tooling` | list of tool names | `[ "nft" ]` | Inspection tools installed on the host. |

### `nixnet.netbirdGroupReconcile` (`modules/netbird-group-reconcile.nix`)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixnet.netbirdGroupReconcile.enable` | boolean | `false` | Run the membership reconciler on a timer. |
| `nixnet.netbirdGroupReconcile.apiUrl` | string | required | NetBird management API base. |
| `nixnet.netbirdGroupReconcile.tokenFile` | path | `/run/secrets/nixnet-mesh-gateway-apitoken` | API token file. |
| `nixnet.netbirdGroupReconcile.bands` | list of band submodules | `[ ]` | Octet ranges mapped to live group names. |
| `nixnet.netbirdGroupReconcile.catchAllGroup` | string | required when `bands` is non-empty | Live group every reconciled peer joins. |
| `nixnet.netbirdGroupReconcile.excludeFromCatchAll.forBand` | null or string | `null` | One band whose members do not join the catch-all group. |
| `nixnet.netbirdGroupReconcile.onBootSec` | string | `"5min"` | Delay before the first reconcile. |
| `nixnet.netbirdGroupReconcile.interval` | string | `"10min"` | Interval between reconciles. |

`nixnet.netbirdGroupReconcile.bands[].min` (integer 0-255, required),
`.bands[].max` (integer 0-255, required), and `.bands[].name` (string,
required).

### `nixnet.netbirdAccessModel` (`modules/netbird-access-model.nix`)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixnet.netbirdAccessModel.enable` | boolean | `false` | Declare the account's access-control shape. |
| `nixnet.netbirdAccessModel.internalGroup` | string | required | Group meaning "all of our own peers"; must be a key of `groups`. |
| `nixnet.netbirdAccessModel.groups` | attribute set of group submodules | `{ }` | Declared groups and their intent. |
| `nixnet.netbirdAccessModel.policies` | attribute set of policy submodules | `{ }` | Declared directional group-to-group grants. |
| `nixnet.netbirdAccessModel.routes` | attribute set of route submodules | `{ }` | Declared route distribution. |
| `nixnet.netbirdAccessModel.audit.enable` | boolean | `false` | Run a read-only audit timer against the live account. |
| `nixnet.netbirdAccessModel.audit.apiUrl` | string | required when audit is enabled | NetBird management API base. |
| `nixnet.netbirdAccessModel.audit.tokenFile` | path | `/run/secrets/nixnet-mesh-gateway-apitoken` | API token file. |
| `nixnet.netbirdAccessModel.audit.onBootSec` | string | `"5min"` | Delay before the first audit. |
| `nixnet.netbirdAccessModel.audit.interval` | string | `"15min"` | Interval between audits. |

`nixnet.netbirdAccessModel.groups.<name>.description` (string, required) and
`.renamedFrom` (null or string, default `null`).
`nixnet.netbirdAccessModel.policies.<name>.from` and `.to` (strings, required),
`.bidirectional` (boolean, default `false`), `.enabled` (boolean, default
`true`), `.renamedFrom` (null or string, default `null`), `.description`
(string, default `""`). `nixnet.netbirdAccessModel.routes.<name>.network`
(string, required), `.distributeTo` (list of strings, required), `.description`
(string, default `""`).

### `nixnet.qos` (`modules/qos.nix`, NixOS only)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixnet.qos.enable` | boolean | `false` | Shape the uplink and classify traffic. |
| `nixnet.qos.engine` | `htb` or `cake` | `htb` | Scheduler: HTB with fq_codel leaves, or CAKE in diffserv8 mode. |
| `nixnet.qos.uplink` | device name | required | Physical device whose egress is shaped. |
| `nixnet.qos.rate` | null or positive integer | `null` | Measured sustainable egress rate in Mbit/s. |
| `nixnet.qos.shaperPercent` | integer 50-100 | `95` | Shaper rate as a percentage of `rate`. |
| `nixnet.qos.classes` | attribute set of class submodules | `{ }` | Declared traffic classes. |
| `nixnet.qos.defaultClass` | string | `"app"` | Class of every unclaimed packet. |
| `nixnet.qos.defaults.enable` | boolean | `true` | Declare the five fleet classes (control, database, drbd, app, bulk). |
| `nixnet.qos.slices.enable` | boolean | `true` | Create one `nixnet-qos-<class>.slice` per class and classify by cgroup first. |
| `nixnet.qos.tunnels` | attribute set of tunnel submodules | `{ }` | Tunnel devices to label or shape. |
| `nixnet.qos.dscp.stamp` | boolean | `true` | Write each class's code point into uplink packets. |
| `nixnet.qos.dscp.trustIncoming` | boolean | `false` | Leave default-class DSCP untouched instead of resetting it. |
| `nixnet.qos.rttMs` | integer 1-1000 | `40` | Round-trip time the AQM is tuned for. |
| `nixnet.qos.memoryLimit` | positive integer | `8` | MiB of packet memory per leaf or CAKE instance. |
| `nixnet.qos.gsoMaxSize` | null or positive integer | `null` | HTB GSO split size; `null` derives it, `65536` disables it. |
| `nixnet.qos.leafArgs` | string | `""` | Extra fq_codel arguments for every HTB leaf. |
| `nixnet.qos.cakeArgs` | string | `""` | Extra CAKE arguments. |
| `nixnet.qos.table` | string | `"nixnet-qos"` | The nftables table this module owns. |
| `nixnet.qos.reconcile.enable` | boolean | `true` | Re-apply when the table or a root qdisc is replaced. |
| `nixnet.qos.reconcile.interval` | string | `"30s"` | Interval between reconcile checks. |
| `nixnet.qos.rendered` | attribute set, read-only | rendered | The exact nft and tc text the units run. |

`nixnet.qos.classes.<name>.description` (string, default `""`), `.priority`
(integer 1-8, required, unique), `.share` (integer 1-100, default `5`),
`.dscp` (integer 0-63 or a code point name, default `"cs0"`), and `.match`
(list of match rules, default `[ ]`).
`nixnet.qos.classes.<name>.match[].protocol` (null, `tcp`, `udp`, or `sctp`;
default `null`), `.ports`, `.dport`, `.sport` (lists of ports or `"from-to"`
strings; default `[ ]`), `.src` and `.dst` (lists of prefixes; default `[ ]`),
`.cgroup` (null or string, default `null`), `.mark` (null or 32-bit integer,
default `null`), and `.markMask` (32-bit integer, default `4294967295`).

`nixnet.qos.tunnels.<device>.rate` (null or positive integer, default `null`:
label when null, shape when set) and `.vxlanPort` (null or port, default
`null`).

### `nixnet.firewallAtomicReload` (`modules/firewall-atomic-reload.nix`, NixOS only)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixnet.firewallAtomicReload.enable` | boolean | `false` | Replace the stock iptables firewall reload with per-table atomic `iptables-restore --noflush` transactions via `fwreload`, falling back to the stock reload on structural changes. Active only when `networking.firewall.enable && !networking.nftables.enable`; otherwise a clean no-op. |
| `nixnet.firewallAtomicReload.package` | package | required when active | Caller-supplied package providing `bin/fwreload`; this module fetches nothing. |
| `nixnet.firewallAtomicReload.rendered` | attribute set, read-only (internal) | rendered | Plain-data rendering (`active`, `enableIPv6`) consumed by the checks; safe to read while disabled. |

### `nixnet.wireless` (`modules/wireless.nix`)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixnet.wireless.enable` | boolean | `false` | Render the declared profiles and radio ranking. |
| `nixnet.wireless.backend` | `networkmanager` | `"networkmanager"` | Association mechanism; the only value today. |
| `nixnet.wireless.nmcli` | string | `nmcli` from the NixOS package, else `nmcli` from `PATH` | The `nmcli` the module's scripts call. |
| `nixnet.wireless.radios` | attribute set of radio submodules | `{ }` | The radios this host has. |
| `nixnet.wireless.networks` | attribute set of network submodules | `{ }` | The Wi-Fi networks this host may join. |
| `nixnet.wireless.powerPolicy.onBattery` | `all` or `preferredOnly` | `preferredOnly` | Which radios stay powered on battery. |
| `nixnet.wireless.powerPolicy.onAc` | `all` or `preferredOnly` | `all` | Which radios stay powered on mains power. |
| `nixnet.wireless.metricBase` | unsigned integer | `100` | Route metric of a radio with priority 0; every radio gets `metricBase + priority`. |
| `nixnet.wireless.profileDirectory` | string | `/run/NetworkManager/system-connections` | Where assembled keyfiles land. |
| `nixnet.wireless.profiles` | attribute set of lines, read-only | rendered | Rendered profile templates, excluding the key. |

`nixnet.wireless.radios.<id>.interface` (string, required), `.kind` (`wifi` or
`wwan`, required), and `.priority` (integer 0-999, required, unique).
`nixnet.wireless.networks.<id>.radio` (string, required), `.ssid` (string,
required), `.security` (`sae`, `wpa-psk`, or `open`; default `sae`),
`.secretFile` (string runtime path, default `""`), `.autoconnect` (boolean,
default `true`), and `.priority` (integer 0-999, default `0`).

### `nixnet.wireguard` (`modules/wireguard.nix`)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixnet.wireguard.enable` | boolean | `false` | Bring up the private transit. |
| `nixnet.wireguard.interface` | interface name | `"wg-nixnet"` | WireGuard interface owned by nixnet. |
| `nixnet.wireguard.addresses` | list of strings | `[ ]` | Private IPv4/IPv6 interface addresses. |
| `nixnet.wireguard.privateKeyFile` | string | required | Runtime file containing the private key. |
| `nixnet.wireguard.secretUnits` | list of strings | `[ ]` | Units that must provision key files before the tunnel starts. |
| `nixnet.wireguard.listenPort` | null or port | `null` | UDP listen port; null leaves the peer outbound-only. |
| `nixnet.wireguard.mtu` | null or integer 576-65535 | `null` | Interface MTU; null lets `wg-quick` choose. |
| `nixnet.wireguard.peers` | attribute set of peer submodules | `{ }` | Named WireGuard peers. |
| `nixnet.wireguard.openFirewall` | boolean | `false` | Open `listenPort` in `nixnet.firewall`. |
| `nixnet.wireguard.forwarding.enable` | boolean | `false` | Enable forwarding only between this tunnel's authenticated peers (NixOS only). |

`nixnet.wireguard.peers.<name>.publicKey` (string matching a WireGuard key,
required), `.presharedKeyFile` (null or string, default `null`), `.endpoint`
(null or string, default `null`), `.persistentKeepalive` (null or integer
1-65535, default `null`), and `.allowedIPs` (list of strings, required and
non-empty).

### `nixnet.yggdrasilNg` (`modules/yggdrasil-ng.nix`)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixnet.yggdrasilNg.enable` | boolean | `false` | Run a node of a closed Yggdrasil-ng mesh. |
| `nixnet.yggdrasilNg.package` | package | `pkgs.callPackage ./pkgs/yggdrasil-ng/package.nix { }` (via `nixosModules.yggdrasil-ng` / `systemManagerModules.yggdrasil-ng`) | The patched Yggdrasil-ng package. |
| `nixnet.yggdrasilNg.interface` | string | `"ygg"` | TUN interface name. |
| `nixnet.yggdrasilNg.mtu` | integer 1280-65535 | `65535` | TUN MTU. |
| `nixnet.yggdrasilNg.listen` | list of strings | `[ ]` | Peer listener URIs; TCP (`tcp`/`tls`/`ws`/`wss`) and UDP (`quic`) ports are opened on the firewall. |
| `nixnet.yggdrasilNg.peers` | list of strings | `[ ]` | Static peers to dial. |
| `nixnet.yggdrasilNg.allowedPublicKeys` | list of strings | `[ ]` | Public keys allowed to peer. |
| `nixnet.yggdrasilNg.groupPassword` | null or string | `null` | Optional shared session password (stored in the Nix store if set). |
| `nixnet.yggdrasilNg.notsentLowat` | unsigned integer | `16384` | `TCP_NOTSENT_LOWAT` on peer sockets; `0` disables it. |
| `nixnet.yggdrasilNg.tcpCongestion` | null or string | `null` | Congestion control for peer sockets. |
| `nixnet.yggdrasilNg.cpuWeight` | integer 1-10000 | `10000` | systemd `CPUWeight` of the node unit. |
| `nixnet.yggdrasilNg.expectedPublicKey` | null or string | `null` | Declared public key; a change restarts the unit and a mismatch warns at start. |
| `nixnet.yggdrasilNg.keyAtLeast` | integer 0-65535 | `0` | Lower bound of the first 16 key bits at generation time. |
| `nixnet.yggdrasilNg.keyBelow` | integer 1-65536 | `65536` | Exclusive upper bound of the first 16 key bits at generation time. |
| `nixnet.yggdrasilNg.stateDir` | path | `/var/lib/yggdrasil-ng` | Root-only identity and public-key directory. |
| `nixnet.yggdrasilNg.ckr.enable` | boolean | `false` | Enable crypto-key routing of IPv4/IPv6 networks. |
| `nixnet.yggdrasilNg.ckr.addresses` | list of strings | `[ ]` | Extra TUN addresses for CKR traffic. |
| `nixnet.yggdrasilNg.ckr.remoteSubnets` | attribute set of string lists | `{ }` | Remote networks keyed by peer public key. |
| `nixnet.yggdrasilNg.ckr.installSystemRoutes` | boolean | `true` | Install remote-subnet routes in the system table. |
| `nixnet.yggdrasilNg.ckr.gateway.enable` | boolean | `false` | Render iptables forwarding and NAT chains for CKR gateway clients (NixOS iptables firewall only). |
| `nixnet.yggdrasilNg.ckr.gateway.exitExcluded` | list of strings | `[ ]` | IPv4 CIDRs that exit-mode clients must never reach. |
| `nixnet.yggdrasilNg.ckr.gateway.clients` | list of client submodules | `[ ]` | CKR clients served by this gateway. |
| `nixnet.yggdrasilNg.failover.enable` | boolean | `false` | Enable cygg gateway failover for routed networks. |
| `nixnet.yggdrasilNg.failover.package` | package | `pkgs.callPackage ./pkgs/cygg/package.nix { }` (via `nixosModules.yggdrasil-ng` / `systemManagerModules.yggdrasil-ng`) | The cygg package. |
| `nixnet.yggdrasilNg.failover.sites` | attribute set of site submodules | `{ }` | Sites, their gateways, and their subnets. |
| `nixnet.yggdrasilNg.failover.intervalSecs` | positive integer | `2` | Seconds between probe rounds. |
| `nixnet.yggdrasilNg.failover.failures` | positive integer | `3` | Missed rounds before another gateway is chosen. |
| `nixnet.yggdrasilNg.failover.holdSecs` | unsigned integer | `30` | Minimum seconds between switches. |
| `nixnet.yggdrasilNg.failover.startupGraceSecs` | unsigned integer | `10` | Seconds after agent start in which nothing is judged. |
| `nixnet.yggdrasilNg.failover.returnToPreferred` | boolean | `false` | Return to the first gateway of a site when it answers again. |
| `nixnet.yggdrasilNg.routeMtu` | attribute set of integers 1280-65535 | `{ }` | Per-peer route MTU; MSS follows as MTU minus 60. |
| `nixnet.yggdrasilNg.ingestForward.enable` | boolean | `false` | Run a socket-proxyd forwarder on the node address into the mesh. |
| `nixnet.yggdrasilNg.ingestForward.address` | string | `""` | The one concrete address the forwarder binds. |
| `nixnet.yggdrasilNg.ingestForward.port` | port | `4318` | Listen and target port. |
| `nixnet.yggdrasilNg.ingestForward.target` | string | `""` | Mesh address the connections are forwarded to. |
| `nixnet.yggdrasilNg.ingestForward.allowFrom` | list of strings | `[ ]` | IPv4 source ranges admitted to the forwarder. |
| `nixnet.yggdrasilNg.ingestForward.fallback.port` | null or port | `null` | Listen port of a second forwarder to a fallback target. |
| `nixnet.yggdrasilNg.ingestForward.fallback.target` | string | `""` | Mesh address of the fallback receiver. |
| `nixnet.yggdrasilNg.ingestForward.fallback.targetPort` | port | `4318` | Port of the fallback receiver. |
| `nixnet.yggdrasilNg.access` | list of access submodules | `[ ]` | Inbound allows on the mesh interface; everything else is dropped. |
| `nixnet.yggdrasilNg.rendered` | attribute set, read-only (internal) | rendered | Plain-data rendering consumed by the checks. |

`nixnet.yggdrasilNg.ckr.gateway.clients[].name` (string, required),
`.address` (client IPv4 address without prefix length, required), `.ranges`
(list of destination IPv4 CIDRs, default `[ ]`), `.masqueradeRanges` (subset
of `ranges` masqueraded when leaving a non-mesh interface, default `[ ]`), and
`.exitAddress` (null or dedicated exit-namespace IPv4 address without prefix
length, default `null`).
`nixnet.yggdrasilNg.failover.sites.<name>.subnets` (list of strings,
required), `.pathProbe` (null or string, default `null`), and `.gateways`
(list, required) of `{ name; key; probe; }`, where `.gateways[].name` and
`.gateways[].key` are required and `.gateways[].probe` defaults to `null`.
`nixnet.yggdrasilNg.access[].from` (list of strings, required), `.protocol`
(`tcp` or `udp`, default `tcp`), `.ports` (list of ports, required), and
`.comment` (string, default `""`).

### `nixnet.netEvents` (`modules/net-events.nix`)

| Option | Type | Default | Purpose |
| --- | --- | --- | --- |
| `nixnet.netEvents.enable` | boolean | `false` | Enable the netlink event dispatcher for network jobs. |
| `nixnet.netEvents.package` | package | required when enabled | Caller-supplied package providing `bin/netevents`. |
| `nixnet.netEvents.serviceName` | string | `"nixnet-net-events"` | Base systemd service name (without `.service`) for the resident listener. |
| `nixnet.netEvents.wantedBy` | list of strings | `[ "system-manager.target" ]` on `system-manager`, else `[ "multi-user.target" ]` | Targets that pull in the resident listener. |
| `nixnet.netEvents.afterUnits` | list of strings | `[ ]` | Units ordered before the listener (so it stops before undo units on deactivation). |
| `nixnet.netEvents.ignoreDevices` | list of strings | `[ ]` | Device names passed via `--ignore-dev` to `netevents until-current`. |
| `nixnet.netEvents.jobs` | attribute set of string lists | `{ }` | Unit name (with suffix) mapped to trigger patterns (`'<kind>'` or `'<kind> <argument>'`). |
| `nixnet.netEvents.untilCurrent` | string, read-only | rendered | Path to the wrapped `netevents until-current` executable for job `ExecStart` lines. |
| `nixnet.netEvents.rendered` | attribute set, read-only (internal) | rendered | Plain-data rendering consumed by the checks. |

### `lib.svcProxyConfig`

`inputs.nixnet.lib.svcProxyConfig` is a pure function, not a module. It takes:

| Argument | Type | Default | Purpose |
| --- | --- | --- | --- |
| `lib` | nixpkgs library | required | The library used to build the output. |
| `services` | attribute set | required | Service registry keyed by name. |
| `machines` | attribute set | `{ }` | Extra `hosts` entries, each `{ lan = "host-or-ip"; }`. |
| `zone` | string | required | Domain the proxy and DNS answer for. |
| `proxyClusterIP` | string | required | ClusterIP the in-cluster nginx listens on. |
| `l4ClusterIpPrefix` | string | required | Prefix used to derive direct L4 ClusterIPs. |
| `upstreamForward` | list of strings | two public resolvers | DNS forwarders for names outside the registry. |

Service fields: `backend` (host:port), `public`, `nb`, `internal`, `l4`, `httpUi`
(booleans), and `slot` (integer used as the L4 ClusterIP offset). The function
returns `nginxConf`, `corednsConfig`, `httpNames`, and `l4Names`. HTTP membership
is explicit on any of `internal`, `public`, or `nb`; an L4 service without
`httpUi` resolves directly to its own ClusterIP.

### `lib.stunnelImage`

`inputs.nixnet.lib.stunnelImage` is a pure function, not a module. It takes:

| Argument | Type | Default | Purpose |
| --- | --- | --- | --- |
| `pkgs` | nixpkgs package set | required | Used for `dockerTools`, `stunnel`, and `cacert`. |
| `name` | string | `"nixnet/stunnel"` | OCI image repository name. |
| `tag` | string | `pkgs.stunnel.version` | OCI image tag. |

It builds a minimal non-root (`65534:65534`) layered OCI image whose
`Entrypoint` is `[ "${pkgs.stunnel}/bin/stunnel" ]` and whose rootfs contains
`pkgs.cacert`.

## Non-NixOS hosts (`system-manager`)

Import `systemManagerModules.core` on a non-NixOS Linux host managed by
[`numtide/system-manager`](https://github.com/numtide/system-manager):

```nix
{
  inputs.nixnet.url = "git+https://git.corbet.ch/corbet-nix/nixnet-corbet-ch.git";
}
{ inputs, ... }:
{
  imports = [ inputs.nixnet.systemManagerModules.core ];
  nixnet.enable = true;
}
```

The core module only uses `environment.etc`, `systemd.services`/`timers`/`path`
units, and a rendered JSON config. On this backend it sets
`environment.etc.hosts.replaceExisting = true` and seeds the hosts file through
a oneshot unit and a `system-manager.preActivationAssertions` hook, because
`system-manager` resolves `/etc` symlinks before systemd services start.

`systemManagerModules.backend` publishes native package names for a foreign
distribution's own package reconciler:

```nix
{ config, ... }:
{
  imports = [ inputs.nixnet.systemManagerModules.backend ];

  nixnet.backend = {
    enable = true;
    netbird.enable = true;
    networkManager.enable = true;
    bluez.enable = true;
  };

  nixarch.packages.pacman = config.nixnet.backend.archPackages;
  nixarch.packages.aur = config.nixnet.backend.aurPackages;
}
```

`nixnet.wireless` checks `nixnet.backend.networkManager`/`.modemManager` on this
backend and `networking.networkmanager`/`networking.modemmanager` on NixOS.

The following modules are exported for NixOS only: `netbird-provider`, `bpftune`,
`qos`, `overlay`, `mesh-gateway`, `netbird-group-reconcile`,
`netbird-access-model`, `ingress`, and `firewall-atomic-reload`. `wireguard`, `yggdrasil-ng`, `wireless`,
`net-events`, `cloudflared-provider`, and `backend` are exported for both planes
(for `yggdrasil-ng`, NixOS-only features such as `ckr.gateway` and
`ingestForward` are guarded and refused by assertions on `system-manager`; for
`net-events`, `wantedBy` defaults to `[ "system-manager.target" ]` on
`system-manager`).

## Security

`nixnetd` runs as a dedicated `nixnetd` system user, not as a `DynamicUser`,
because it must own the hosts file it atomically renames over. It runs with
`NoNewPrivileges`, `ProtectSystem = "strict"`, and `RuntimeDirectory`/
`StateDirectory` scoped to `/run/nixnet` and `nixnet.daemon.stateDir`. It is
granted `CAP_NET_ADMIN` only when some uplink has `publish.routeMetric = true`,
and `CAP_NET_RAW` only when some transport uses `icmp` or `bindToInterface`. A
peers-only install using TCP/HTTP probes gets no elevated capabilities.

`nixnet-netbird-reprovision.service` runs as root, because it drives
`netbird up`/`down` and reads the setup-key secret, but it is a rate-limited,
`flock`-guarded oneshot rather than a resident privileged process.

Wireless keys are never rendered into the Nix store: `secretFile` is a runtime
path whose first line is appended to a root-owned, mode-0600 profile at
activation. A path under `/nix/store` is an evaluation error.

## The packages

Nothing is compiled in this repository. `cnwk` (`nixnetd`/`nixnetctl`) and
`cygg` (`cygg` and our Yggdrasil-ng build) live as `cnwk/` and `cygg/` in
`corbet-infra/chqt`, and `dnsreconcile` lives in `corbet-infra/chqz`; each
publishes static x86_64 Linux binaries as a release. `pkgs/nixnet`,
`pkgs/cygg`, `pkgs/yggdrasil-ng` and `pkgs/dnsreconcile` fetch them by
version and checksum (change `version` and the hashes together to move to
a new release):

```sh
nix build .#nixnet
```

## Checks and tests

`checks.<system>` contains two kinds of output.

- `eval-checks` evaluates real NixOS configurations (through nixpkgs'
  `eval-config.nix`) and asserts on rendered values: core service and path
  handling, mesh-gateway units, overlay rules and assertions, access-model
  assertions, ingress rules, source invariants, firewall rendering (DHCP
  accepts in both directions, derived confinement, table collisions, refusals),
  QoS rendering, Yggdrasil-ng rendering, and `net-events` rendering (including
  `system-manager` target defaults and assertions). It fails if any individual
  check fails.
- `behaviour-coverage` links the behaviour ids declared in `BEHAVIORS.md` to the
  ids the VM tests claim, and fails on an unaccounted id, a stale waiver, or a
  check naming an undeclared id.
- `vm-<slug>` runs the VM tests, each also exposed under the behaviour ids it
  proves (for example `checks.<system>.FW-4`). The slugs are
  `dhcp-addressing`, `firewall-apply-failure`, `firewall-autorevert`,
  `firewall-foreign-table`, `firewall-reconcile`, `hosts-single-writer`,
  `lastknowngood-staleness`, `qos-cake-latency`, `qos-encap-facts`,
  `qos-forwarded-encap`, `qos-htb-latency`, `qos-refusals`, `qos-tunnel`,
  `wireguard-transit`, `wireless-association`, `wireless-backend-boundary`,
  `wireless-declaration`, `wireless-outranks-modem`, `wireless-power-policy`,
  `wireless-secret-handling`, `yggdrasil-mesh`, `yggdrasil-ckr`,
  `yggdrasil-ckr-failover`, `yggdrasil-ckr-source-binding`,
  `yggdrasil-ckr-mixed-role`, and `yggdrasil-ckr-autofailover`.

The sets that only declare refusals (`vm-qos-refusals`,
`vm-wireless-backend-boundary`, `vm-wireless-declaration`, and
`refusals-wireless-secret-handling`, the evaluation half of that test) boot
nothing and stay in `checks`.

The VM tests boot real kernels and assert on kernel and unit state, including
reachability from a second node. They need `/dev/kvm` to run quickly; without
it QEMU falls back to emulation. Those run on demand only: they are not under
`checks`, `nix flake check` does not start them and no CI job does. CI
evaluates each one without building it and ends with the list of what was not
run. Behaviour coverage therefore says which behaviours a test claims, not that
the test has run.

Run the suite with any of:

```sh
nix flake check
nix build .#checks.x86_64-linux.eval-checks
nix build .#checks.x86_64-linux.behaviour-coverage
nix build -L .#vm-firewall-reconcile   # a VM test, on demand
```

The firewall render checks can also be evaluated directly:

```sh
nix-instantiate --eval --strict experiments/render-check.nix -A ok
```

CI selects and runs these checks through the ccid runner described in
`.ci/README.md`; the Rust unit tests for the daemon itself run in
`corbet-infra/chqt` (`cnwk/`).

## Relationship to sibling repositories

Releases this repository takes:

- `corbet-infra/chqt` (`cnwk/`) — the daemon (`nixnetd`/`nixnetctl`); this
  repository supplies its configuration and systemd units.
- `corbet-infra/chqt` (`cygg/`) — the gateway failover agent used by
  `nixnet.yggdrasilNg.failover`, and our Yggdrasil-ng build (the patches
  live there).
- `corbet-infra/chqz` — the `dnsreconcile` release consumed by the ingress
  module.

No sibling `nix*` repository lists this repository as a flake input. Consumers
import it directly through its `nixosModules`, `systemManagerModules`,
`packages`, and `lib` outputs.

Other independent projects in the same family include
[nixram](https://git.corbet.ch/corbet-nix/nixram-corbet-ch),
[nixarch](https://git.corbet.ch/corbet-nix/nixarch-corbet-ch),
[nixvps](https://git.corbet.ch/corbet-nix/nixvps-corbet-ch),
[nixremote](https://git.corbet.ch/corbet-nix/nixremote-corbet-ch), and
[nixsh](https://git.corbet.ch/corbet-nix/nixsh-corbet-ch). They can be used
alongside nixnet or independently.

## Licence

Outbound licence is `MIT OR Apache-2.0`. See `LICENSE-MIT` and `LICENSE-APACHE`; every source file carries `SPDX-License-Identifier: MIT OR Apache-2.0`.
