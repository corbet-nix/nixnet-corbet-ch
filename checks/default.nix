# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/default.nix
#
# Two sets: `gating`, EVAL-TIME assertions on rendered module values (this
# file), the refusal sets of ./vm and other checks that need no machine, which become the flake's
# `checks`; and `onDemand`, the VM tests in ./vm, which boot machines and
# assert on what the kernel actually did, and which no CI job starts.
#
# The split is not arbitrary. Eval-time checks answer "what does this
# module render", and that is all they can answer -- a rendered-ruleset
# string comparison passes for a rule that loads and matches nothing, and
# a rendered unit passes for a daemon that cannot write the file it
# exists to write. Everything whose failure mode is "the machine is
# unreachable" belongs in ./vm, on a booted machine, asserted from a
# second one.
#
# The eval-time half below is real NixOS evaluation via nixpkgs' own
# eval-config.nix, not a bare `lib.evalModules` stub -- these checks touch
# `users.users`/`users.groups` and `systemd.services.*.serviceConfig`,
# real option surface a hand-rolled stub would have to reimplement anyway.

# `moduleDir` rather than one path per module: ./vm probes for modules that do
# not exist yet (the firewall fold-in) and must be able to say "modules/
# firewall.nix does not exist" instead of aborting evaluation of every other
# check on a missing import.
{
  pkgs,
  nixpkgs,
  nixnetModule,
  nixnetPackageFile,
  dnsreconcilePackageFile,
  yggdrasilNgPackageFile ? null,
  cyggPackageFile ? null,
  cyggPackage ? null,
  stunnelImage ? import ../lib/stunnel-image.nix,
  meshGatewayModule,
  overlayModule,
  moduleDir,
}:

let
  lib = pkgs.lib;

  # The minimal-but-complete NixOS baseline every evaluation below needs.
  baseline = {
    _module.args.nixnetPackageFile = nixnetPackageFile;
    _module.args.dnsreconcilePackageFile = dnsreconcilePackageFile;
    _module.args.yggdrasilNgPackageFile = yggdrasilNgPackageFile;
    _module.args.cyggPackageFile = cyggPackageFile;
    boot.loader.grub.enable = false;
    fileSystems."/" = {
      device = "none";
      fsType = "tmpfs";
    };
    system.stateVersion = "25.05";
  };

  evalModules =
    mods:
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      system = "x86_64-linux";
      modules = mods ++ [ baseline ];
    }).config;

  # Evaluate nixnet (always enabled, one minimal peer so
  # systemd.services.nixnetd actually renders) plus whatever `extraConfig`
  # a test needs, against a minimal-but-complete NixOS configuration.
  evalFor =
    extraConfig:
    evalModules [
      nixnetModule
      {
        nixnet.enable = true;
        nixnet.peers.example = {
          hostnames = [ "example" ];
          transports = [
            {
              address = "192.0.2.10";
              priority = 10;
              probe = {
                method = "tcp";
                port = 22;
              };
            }
          ];
        };
      }
      extraConfig
    ];

  # One test result. `detail` is only read when `ok == false` (in the
  # failure report below), but it's always a plain string here so
  # forcing it is never a surprise.
  check = name: ok: detail: { inherit name ok detail; };

  # Use a nested state path in the main fixture so the ordinary service
  # checks and the path-preservation regression share one NixOS evaluation.
  cfg = evalFor {
    nixnet.daemon.stateDir = "/var/lib/nixnet/nested-state";
  };
  nixnetdService = cfg.systemd.services.nixnetd.serviceConfig;

  # The split-horizon route is an independent plane. An internal-only HTTP
  # service must get nginx + CoreDNS without pretending to be public or an
  # overlay peer; an unexposed registry entry must still render nothing.
  svcProxyFixture = (import ../lib/svc-proxy-config.nix) {
    inherit lib;
    zone = "example.test";
    proxyClusterIP = "10.42.64.95";
    l4ClusterIpPrefix = "10.42.64";
    services = {
      hidden = {
        backend = "10.42.64.200:8080";
        public = false;
        nb = false;
      };
      internal-only = {
        backend = "10.42.64.81:8080";
        internal = true;
        public = false;
        nb = false;
      };
      nb-only = {
        backend = "10.42.64.201:8080";
        nb = true;
      };
      public-only = {
        backend = "10.42.64.202:8080";
        public = true;
      };
    };
  };

  results = [
    (check "svc-proxy/internal-only-is-a-named-http-route" (
      svcProxyFixture.httpNames == [
        "internal-only"
        "nb-only"
        "public-only"
      ]
    ) "httpNames: ${builtins.toJSON svcProxyFixture.httpNames}")

    (check "svc-proxy/internal-only-nginx-preserves-host-and-backend" (
      lib.hasInfix "server_name internal-only.example.test" svcProxyFixture.nginxConf
      && lib.hasInfix "proxy_pass http://10.42.64.81:8080" svcProxyFixture.nginxConf
      && lib.hasInfix "proxy_set_header Host $host" svcProxyFixture.nginxConf
    ) "internal-only nginx route is incomplete")

    (check "svc-proxy/internal-only-coredns-points-at-proxy"
      (lib.hasInfix "10.42.64.95 internal-only.example.test" svcProxyFixture.corednsConfig)
      "internal-only CoreDNS answer does not point at the split-horizon proxy"
    )

    (check "svc-proxy/unexposed-http-stays-absent" (
      !(lib.hasInfix "hidden.example.test" svcProxyFixture.nginxConf)
      && !(lib.hasInfix "hidden.example.test" svcProxyFixture.corednsConfig)
    ) "an entry with internal/public/nb all false leaked into a named route")

    # THE regression this file exists for. Pre-fix, `DynamicUser = true`
    # sat here and nixnetd's boot-time-seeded hostsFile could never be
    # renamed-over by its own per-boot-random UID -- unconditionally, not
    # intermittently (POSIX sticky-bit semantics: unlink/rename is
    # restricted to the file's owner, the directory's owner, or a
    # privileged process, and a non-root DynamicUser is never any of
    # those against a root-owned file). Post-fix: no DynamicUser, a fixed
    # User/Group instead. This check fails against the pre-fix module and
    # passes against the post-fix one -- verified both ways while writing
    # it, not just asserted after the fact.
    (check "nixnetd-fixed-user/no-dynamic-user" (
      !(nixnetdService ? DynamicUser) || nixnetdService.DynamicUser != true
    ) "serviceConfig.DynamicUser: ${builtins.toJSON (nixnetdService.DynamicUser or null)}")

    (check "nixnetd-fixed-user/runs-as-nixnetd-user" (
      (nixnetdService.User or null) == "nixnetd"
    ) "serviceConfig.User: ${builtins.toJSON (nixnetdService.User or null)}")

    (check "nixnetd-fixed-user/runs-as-nixnetd-group" (
      (nixnetdService.Group or null) == "nixnetd"
    ) "serviceConfig.Group: ${builtins.toJSON (nixnetdService.Group or null)}")

    (check "nixnetd-fixed-user/user-declared" (
      cfg.users.users ? nixnetd
    ) "users.users keys: ${builtins.toJSON (builtins.attrNames cfg.users.users)}")

    (check "nixnetd-fixed-user/group-declared" (
      cfg.users.groups ? nixnetd
    ) "users.groups keys: ${builtins.toJSON (builtins.attrNames cfg.users.groups)}")

    (check "nixnetd/state-directory-preserves-nested-path" (
      (nixnetdService.StateDirectory or null) == "nixnet/nested-state"
    ) "serviceConfig.StateDirectory: ${builtins.toJSON (nixnetdService.StateDirectory or null)}")

    (check "stunnel-image/default-image-name-and-tag" (
      (stunnelImage { inherit pkgs; }).imageName == "nixnet/stunnel"
      && (stunnelImage { inherit pkgs; }).imageTag == pkgs.stunnel.version
    ) "default stunnel image name/tag do not match nixnet/stunnel:${pkgs.stunnel.version}")

    (check "stunnel-image/custom-image-name-overrides" (
      (stunnelImage {
        inherit pkgs;
        name = "example/stunnel";
        tag = "1.0";
      }).imageName == "example/stunnel"
    ) "custom stunnel image name does not override the default")

  ];

  # ---------------------------------------------------------------------
  # mesh-gateway: unit wiring that prevents an overlay outage.
  #
  # A separate evaluation, because mesh-gateway is a standalone module
  # with its own required options and none of core.nix's fixture above
  # applies to it. Every value here is a placeholder -- these checks read
  # rendered unit WIRING (ordering edges, dependency strength, restart
  # policy), never anything that would need a real key, a real API, or a
  # real binary. `ageKeyFile`/`*Secret` are deliberately absolute string
  # paths rather than `./fixture` files: `types.path` accepts them
  # unchanged, so the rendered RequiresMountsFor= is a stable, assertable
  # literal instead of a store hash that changes on every edit.
  # ---------------------------------------------------------------------
  mgAgeKey = "/var/lib/example/age.key";
  mgSetupKey = "/var/lib/example/setupkey.enc";

  # A deliberately STORE-path secret, to pin the filtering direction below.
  mgStoreSecret = pkgs.writeText "nixnet-fake-sealed-secret" "not-a-real-secret";

  mgCfg = evalModules [
    meshGatewayModule
    {
      nixnet.meshGateway = {
        enable = true;
        package = pkgs.coreutils; # never executed at eval time
        managementUrl = "https://mesh.example.com";
        apiUrl = "https://mesh.example.com/api";
        ageKeyFile = mgAgeKey;
        setupKeySecret = mgSetupKey;
        # NOT a sibling of setupKeySecret by accident: this one is a store
        # path so the two apitoken/setupkey units together cover both sides
        # of the store-path filter in one evaluation.
        apiTokenSecret = mgStoreSecret;
      };
    }
  ];

  mgUnseal = mgCfg.systemd.services.nixnet-mesh-gateway-setupkey-unseal;
  mgGateway = mgCfg.systemd.services.nixnet-mesh-gateway;
  mgUnsealUnits = [
    "nixnet-mesh-gateway-setupkey-unseal.service"
    "nixnet-mesh-gateway-apitoken-unseal.service"
  ];

  meshGatewayResults = [
    # THE regression this block exists for. The unseal ran before the
    # filesystem holding its age key was mounted -- a 10-second loss --
    # and because a Type=oneshot failure latches, the overlay stayed down
    # until a human intervened. RequiresMountsFor= makes systemd derive
    # that ordering from the path itself, so no consumer has to name a
    # mount unit.
    (check "mesh-gateway/unseal-orders-after-age-key-mount"
      (lib.elem mgAgeKey (lib.toList (mgUnseal.unitConfig.RequiresMountsFor or [ ])))
      "unitConfig.RequiresMountsFor: ${builtins.toJSON (mgUnseal.unitConfig.RequiresMountsFor or null)}"
    )

    (check "mesh-gateway/unseal-orders-after-secret-mount"
      (lib.elem mgSetupKey (lib.toList (mgUnseal.unitConfig.RequiresMountsFor or [ ])))
      "unitConfig.RequiresMountsFor: ${builtins.toJSON (mgUnseal.unitConfig.RequiresMountsFor or null)}"
    )

    # Defence in depth: a transient unreadable secret must retry, not
    # latch. Type=oneshot rejects Restart=always/on-success, so on-failure
    # is both the correct and the only usable mode here.
    # The other direction of the same filter. A store path must NOT appear:
    # /nix/store is up before systemd starts anything, and `toString` on a
    # store path drops its string context, so letting one through would make
    # this unit's derivation reference it without declaring the dependency.
    (check "mesh-gateway/unseal-excludes-store-paths"
      (
        !(lib.any (lib.hasPrefix builtins.storeDir) (
          lib.toList (
            mgCfg.systemd.services.nixnet-mesh-gateway-apitoken-unseal.unitConfig.RequiresMountsFor or [ ]
          )
        ))
      )
      "apitoken unseal RequiresMountsFor: ${
        builtins.toJSON (
          mgCfg.systemd.services.nixnet-mesh-gateway-apitoken-unseal.unitConfig.RequiresMountsFor or null
        )
      }"
    )

    # ...and the age key must still survive that filter on the very same unit,
    # so "exclude store paths" can never degrade into "exclude everything".
    (check "mesh-gateway/unseal-keeps-age-key-alongside-store-secret"
      (lib.elem mgAgeKey (
        lib.toList (
          mgCfg.systemd.services.nixnet-mesh-gateway-apitoken-unseal.unitConfig.RequiresMountsFor or [ ]
        )
      ))
      "apitoken unseal RequiresMountsFor: ${
        builtins.toJSON (
          mgCfg.systemd.services.nixnet-mesh-gateway-apitoken-unseal.unitConfig.RequiresMountsFor or null
        )
      }"
    )

    (check "mesh-gateway/unseal-retries-on-failure" (
      (mgUnseal.serviceConfig.Restart or null) == "on-failure"
    ) "serviceConfig.Restart: ${builtins.toJSON (mgUnseal.serviceConfig.Restart or null)}")

    # The dependency-strength half of the same incident: with `requires`,
    # a failed unseal CANCELS the gateway's start job and nothing ever
    # re-queues it, so the unseal succeeding later fixes nothing. These
    # two checks are a matched pair -- the ordering edge must SURVIVE
    # while the hard requirement must be GONE. Dropping both would
    # "pass" the second check while silently making startup racy.
    (check "mesh-gateway/does-not-hard-require-unseals" (
      !(lib.any (u: lib.elem u (mgGateway.requires or [ ])) mgUnsealUnits)
    ) "requires: ${builtins.toJSON (mgGateway.requires or null)}")

    (check "mesh-gateway/still-orders-after-unseals" (lib.all (
      u: lib.elem u (mgGateway.after or [ ])
    ) mgUnsealUnits) "after: ${builtins.toJSON (mgGateway.after or null)}")

    (check "mesh-gateway/still-wants-unseals" (lib.all (
      u: lib.elem u (mgGateway.wants or [ ])
    ) mgUnsealUnits) "wants: ${builtins.toJSON (mgGateway.wants or null)}")
  ];

  # ---------------------------------------------------------------------
  # overlay: the confinement must not be silently droppable.
  #
  # These rules used to ride on networking.firewall.extraCommands, which the
  # iptables backend alone honours -- so on a host with the nixpkgs firewall
  # disabled (what every nftables-native firewall requires) a DENY rule
  # vanished with no error at all. The checks below pin the properties that
  # make that impossible now: an owned table, rendered per address family,
  # and no dependence on the firewall module's escape hatch.
  # ---------------------------------------------------------------------
  overlayCfg = evalModules [
    overlayModule
    (moduleDir + "/ingress.nix")
    (moduleDir + "/netbird-access-model.nix")
    {
      nixnet.overlay = {
        enable = true;
        managementUrl = "https://mesh.example.com";
        hostname = "router";
        setupKeyFile = "/run/secrets/nixnet-overlay-key";
        overlayInterface = "wt0";
        # Dual-stack on purpose: a v4-only fixture cannot catch a v6 rule
        # landing in a chain no v6 packet can reach, which is the exact
        # mistake the per-family split exists to prevent.
        advertiseRoutes = [
          "192.0.2.0/24"
          "2001:db8:42::/64"
        ];
        confineExternalRanges = [
          "198.51.100.192/26"
          "2001:db8:ff::/64"
        ];
        confineExternalAllow = [
          "192.0.2.6"
          "2001:db8:42::6"
        ];
      };
      nixnet.netbirdAccessModel = {
        enable = true;
        internalGroup = "internal";
        groups.internal.description = "All internally managed peers.";
        audit.apiUrl = "https://mesh.example.com/api";
      };
      nixnet.ingress = {
        enable = true;
        tunnelId = "00000000-0000-0000-0000-000000000001";
        credentialsFile = "/run/secrets/cloudflared-credentials.json";
        edgeIpVersion = "6";
        transportProtocol = "http2";
        ingress = [
          {
            hostname = "app.example.com";
            path = "^/hook$";
            service = "http://127.0.0.1:8080";
          }
        ];
        dnsReconcile = {
          enable = true;
          apiTokenFile = "/run/secrets/cloudflare-api-token";
          zone = "example.com";
          foreignTunnels = [ "00000000-0000-0000-0000-00000000f0f0.cfargotunnel.com" ];
          mgmtRecords = {
            "mgmt.example.com" = "192.0.2.23";
          };
        };
      };
    }
  ];

  overlayRules = overlayCfg.nixnet.overlay.ruleset;

  overlayResults = [
    # THE regression. If either of these strings ever comes back, a deny rule
    # is once again one `networking.firewall.enable = false` away from
    # silently not existing.
    # Asserted against the EVALUATED value, not the module's source text.
    # A source grep cannot tell a live `networking.firewall.extraCommands =`
    # from the prose explaining why this module stopped using one, so it
    # fails the moment the file documents its own history -- and the only
    # way to satisfy it becomes deleting the documentation. What actually
    # matters is that this module CONTRIBUTES nothing there, which is
    # exactly what the rendered config says.
    # Keyed on THIS module's own fingerprint rather than on the field being
    # empty: nixpkgs' firewall module contributes its own nat/forward
    # teardown helpers to extraCommands unconditionally, so "empty" is never
    # true and an emptiness check would fail against a perfectly correct
    # module. What must be absent is anything nixnet put there -- its chain
    # name, and the overlay interface its masquerade named.
    (check "overlay/contributes-no-firewall-extraCommands"
      (
        !(lib.hasInfix "NIXNET-EXT-CONFINE" overlayCfg.networking.firewall.extraCommands)
        && !(lib.hasInfix "wt0" overlayCfg.networking.firewall.extraCommands)
      )
      "networking.firewall.extraCommands: ${builtins.toJSON overlayCfg.networking.firewall.extraCommands}"
    )

    (check "overlay/contributes-no-firewall-extraStopCommands"
      (
        !(lib.hasInfix "NIXNET-EXT-CONFINE" overlayCfg.networking.firewall.extraStopCommands)
        && !(lib.hasInfix "wt0" overlayCfg.networking.firewall.extraStopCommands)
      )
      "networking.firewall.extraStopCommands: ${builtins.toJSON overlayCfg.networking.firewall.extraStopCommands}"
    )

    (check "overlay/owns-its-own-table" (lib.hasInfix "table inet nixnet-overlay {" overlayRules)
      "rendered ruleset:\n${overlayRules}"
    )

    # Family separation, both directions. A v4 source range must jump to the
    # v4 chain and a v6 source range to the v6 chain -- crossing them yields
    # rules that read as coverage but can never match a packet.
    (check "overlay/v4-source-jumps-to-v4-chain"
      (lib.hasInfix "ip saddr 198.51.100.192/26 jump ext-confine-v4" overlayRules)
      "rendered ruleset:\n${overlayRules}"
    )

    (check "overlay/v6-source-jumps-to-v6-chain"
      (lib.hasInfix "ip6 saddr 2001:db8:ff::/64 jump ext-confine-v6" overlayRules)
      "rendered ruleset:\n${overlayRules}"
    )

    (check "overlay/v6-route-dropped-in-the-v6-chain-only" (
      let
        v6ChainBody = lib.last (lib.splitString "chain ext-confine-v6 {" overlayRules);
        v4ChainBody = lib.head (lib.splitString "chain ext-confine-v6 {" overlayRules);
      in
      lib.hasInfix "ip6 daddr 2001:db8:42::/64 drop" v6ChainBody
      && !(lib.hasInfix "ip6 daddr" v4ChainBody)
    ) "rendered ruleset:\n${overlayRules}")

    # The confinement has to run ahead of any filter-priority chain, or
    # NetBird's own dynamic accept could be evaluated first.
    (check "overlay/confinement-hooks-prerouting-at-raw-priority"
      (lib.hasInfix "type filter hook prerouting priority raw;" overlayRules)
      "rendered ruleset:\n${overlayRules}"
    )

    # Masquerade is v4-only by design: NATing an advertised v6 prefix would
    # destroy the end-to-end addressing that is the reason to advertise it.
    (check "overlay/masquerades-v4-only" (
      lib.hasInfix "ip saddr 192.0.2.0/24 oifname \"wt0\" masquerade" overlayRules
      && !(lib.hasInfix "ip6 saddr 2001:db8:42::/64 oifname \"wt0\" masquerade" overlayRules)
    ) "rendered ruleset:\n${overlayRules}")

    # v6 forwarding must not be enabled unless a v6 prefix is actually
    # advertised -- turning on a forwarding plane this module writes no rules
    # for is strictly worse than leaving it off.
    (check "overlay/v6-forwarding-follows-a-v6-route" (
      (overlayCfg.boot.kernel.sysctl."net.ipv6.conf.all.forwarding" or null) == 1
    ) "sysctl: ${builtins.toJSON overlayCfg.boot.kernel.sysctl}")

    (check "overlay/unit-survives-a-firewall-restart"
      (lib.elem "firewall.service" (overlayCfg.systemd.services.nixnet-overlay-firewall.partOf or [ ]))
      "partOf: ${builtins.toJSON (overlayCfg.systemd.services.nixnet-overlay-firewall.partOf or null)}"
    )
  ];

  # A second evaluation proving the v6 forwarding sysctl is NOT set when only
  # v4 is advertised. Without this, the check above would pass just as happily
  # against a module that turned v6 forwarding on unconditionally.
  overlayV4OnlyCfg = evalModules [
    overlayModule
    (moduleDir + "/netbird-access-model.nix")
    (moduleDir + "/netbird-group-reconcile.nix")
    {
      nixnet.overlay = {
        enable = true;
        managementUrl = "https://mesh.example.com";
        hostname = "router";
        setupKeyFile = "/run/secrets/nixnet-overlay-key";
        advertiseRoutes = [ "192.0.2.0/24" ];
        confineExternalRanges = [ "198.51.100.192/26" ];
      };
      nixnet.netbirdAccessModel = {
        enable = true;
        internalGroup = "internal";
        groups.internal.description = "All internally managed peers.";
        audit.apiUrl = "https://mesh.example.com/api";
      };
      nixnet.netbirdGroupReconcile = {
        enable = true;
        apiUrl = "https://mesh.example.com/api";
      };
    }
  ];

  overlayV4OnlyResults = [
    (check "overlay/v4-only-does-not-enable-v6-forwarding" (
      !(overlayV4OnlyCfg.boot.kernel.sysctl ? "net.ipv6.conf.all.forwarding")
    ) "sysctl: ${builtins.toJSON overlayV4OnlyCfg.boot.kernel.sysctl}")

    (check "overlay/v4-only-renders-no-v6-chain" (
      !(lib.hasInfix "ext-confine-v6" overlayV4OnlyCfg.nixnet.overlay.ruleset)
    ) "rendered ruleset:\n${overlayV4OnlyCfg.nixnet.overlay.ruleset}")
  ];

  # The access-model is exported as a standalone NixOS module. Its optional
  # integration with group reconciliation must not make that export depend on
  # importing the sibling module, while still supplying the shared default
  # when both are present.
  accessModelResults = [
    (check "netbird-access-model/imports-standalone" (
      !(overlayCfg.nixnet ? netbirdGroupReconcile)
      && overlayCfg.nixnet.netbirdAccessModel.internalGroup == "internal"
    ) "standalone module unexpectedly requires or defines nixnet.netbirdGroupReconcile")

    (check "netbird-access-model/defaults-reconciler-catch-all" (
      overlayV4OnlyCfg.nixnet.netbirdGroupReconcile.catchAllGroup == "internal"
    ) "catchAllGroup: ${builtins.toJSON overlayV4OnlyCfg.nixnet.netbirdGroupReconcile.catchAllGroup}")
  ];

  ingressTunnelId = "00000000-0000-0000-0000-000000000001";
  ingressTunnel = overlayCfg.services.cloudflared.tunnels.${ingressTunnelId};
  ingressResults = [
    (check "ingress/uses-native-edge-ip-option" (
      ingressTunnel.edgeIPVersion == "6"
    ) "edgeIPVersion: ${builtins.toJSON ingressTunnel.edgeIPVersion}")

    (check "ingress/uses-native-transport-option" (
      ingressTunnel.protocol == "http2"
    ) "protocol: ${builtins.toJSON ingressTunnel.protocol}")

    (check "ingress/dns-reconciler-waits-for-token-mount"
      (lib.elem "/run/secrets/cloudflare-api-token" (
        lib.toList (
          overlayCfg.systemd.services.nixnet-ingress-dns-reconcile.unitConfig.RequiresMountsFor or [ ]
        )
      ))
      "RequiresMountsFor: ${
        builtins.toJSON (
          overlayCfg.systemd.services.nixnet-ingress-dns-reconcile.unitConfig.RequiresMountsFor or null
        )
      }"
    )

    # one owner per record at run time: a record that points at a foreign tunnel is skipped, never flipped back
    (check "ingress/dns-reconciler-leaves-foreign-tunnel-records" (
      let
        records = builtins.fromJSON overlayCfg.nixnet.ingress.dnsReconcile.recordsJson;
      in
      records.foreign == [ "00000000-0000-0000-0000-00000000f0f0.cfargotunnel.com" ]
    ) "recordsJson: ${overlayCfg.nixnet.ingress.dnsReconcile.recordsJson}")

    (check "ingress/dns-reconciler-runs-dnsreconcile-binary"
      (
        let
          svc = overlayCfg.systemd.services.nixnet-ingress-dns-reconcile;
          execStart = svc.serviceConfig.ExecStart or "";
          pathStr = lib.concatMapStringsSep ":" toString (svc.path or [ ]);
        in
        lib.hasInfix "/bin/dnsreconcile" execStart
        && lib.hasInfix "--records" execStart
        && lib.hasInfix "--token-file" execStart
        && lib.hasInfix "/run/secrets/cloudflare-api-token" execStart
        && lib.hasInfix "--yes" execStart
        && (svc.script or "") == ""
        && !(lib.hasInfix "curl" pathStr)
        && !(lib.hasInfix "jq" pathStr)
      )
      "service: ${builtins.toJSON overlayCfg.systemd.services.nixnet-ingress-dns-reconcile.serviceConfig}"
    )

    (check "ingress/dns-reconciler-records-json-schema" (
      let
        records = builtins.fromJSON overlayCfg.nixnet.ingress.dnsReconcile.recordsJson;
      in
      records == {
        zone = "example.com";
        tunnel = "00000000-0000-0000-0000-000000000001.cfargotunnel.com";
        foreign = [ "00000000-0000-0000-0000-00000000f0f0.cfargotunnel.com" ];
        cnames = [ "app.example.com" ];
        a = {
          "mgmt.example.com" = "192.0.2.23";
        };
      }
    ) "recordsJson: ${overlayCfg.nixnet.ingress.dnsReconcile.recordsJson}")
  ];

  # Source-text checks for the two assertions, rather than reading the
  # evaluated `config.assertions` list: that list is the FULL system's,
  # every module's, not just nixnet's -- forcing every entry's `.message`
  # (which `lib.any`/`hasInfix` needs to do) evaluates unrelated modules'
  # assertion strings too, and at least one of those (filesystems.nix's
  # topological-sort message, tripped by this file's own minimal fake
  # `fileSystems."/"`) throws on a stub this bare. Reading the module's
  # own source text sidesteps that class of fragility entirely and is
  # exactly as meaningful for what these two checks actually assert:
  # which literal assertions modules/core.nix's own code declares.
  coreSrc = builtins.readFile ../modules/core.nix;

  sourceResults = [
    # The obsolete "hostsFile must not live under stateDir" assertion
    # existed solely to guard against DynamicUser's own StateDirectory=
    # relocation to /var/lib/private/<name> (0700 root:root) -- that
    # relocation only ever happens under DynamicUser=true, so with it gone
    # the guard was dead code protecting against something that can no
    # longer happen. Confirms it was actually deleted, not just made
    # unreachable.
    (check "nixnetd-fixed-user/stale-relocation-assertion-removed" (
      !(lib.hasInfix "relocated by systemd (DynamicUser=true)" coreSrc)
    ) "found the retired assertion's own text still in modules/core.nix")

    # The still-valid assertion (stateDir must live under /var/lib/) must
    # survive the edit -- this fix touches the same `assertions` list, and
    # a careless removal of the WHOLE block instead of just the one stale
    # entry would silently drop a genuinely load-bearing check.
    (check "nixnetd-fixed-user/statedir-location-assertion-survives"
      (lib.hasInfix "live under /var/lib/" coreSrc)
      "did not find the surviving assertion's text in modules/core.nix"
    )

    # An option example is published text: a hardware address in it is the
    # documentation unicast range of RFC 7042 (00:00:5e:00:53:xx) or the
    # obvious placeholder, never the address of a real device.
    (
      let
        macs = map builtins.head (
          builtins.filter builtins.isList (
            builtins.split "(([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2})" coreSrc
          )
        );
        real = builtins.filter (
          m: !(lib.hasPrefix "00:00:5e:00:53:" (lib.toLower m) || m == "aa:bb:cc:dd:ee:ff")
        ) macs;
      in
      check "examples/documentation-hardware-addresses-only" (
        real == [ ]
      ) "modules/core.nix carries ${toString (builtins.length real)} hardware address(es) outside the documentation range"
    )
  ];

  # ---------------------------------------------------------------------
  # firewall: the whole eval-time suite for modules/firewall.nix, which
  # lives in experiments/render-check.nix and until now ran nowhere.
  #
  # That file is the ONLY test of the firewall's derivations and refusals
  # -- the DHCP accepts appearing when a host declares `addressing.v4 =
  # "dhcp"` AND being absent when it does not, the confinement CIDRs, the
  # anti-lockout refusal, the typo refusal, the two-tables collision -- and
  # it was reachable only by hand, from a command line in the README. CI
  # ran `nix flake check`, `nix flake check` never imported it, so every
  # one of those assertions was decoration. The three firewall behaviours
  # that DO have VM tests (FW-2, FW-3, OWN-1) cover none of the refusals,
  # because a refusal's whole point is that it happens on the build host
  # and no machine ever boots.
  #
  # Imported here rather than moved, to keep this the smallest change that
  # closes the gap; experiments/ describes itself as disposable, so the
  # file's real home is checks/, and moving it is a follow-up that must not
  # be the thing blocking these assertions from running.
  #
  # Every attribute it exposes is a boolean; `ok` is their conjunction and
  # is skipped here so a failure reports the individual claim by NAME
  # rather than as one opaque false.
  renderCheck = import ../experiments/render-check.nix {
    inherit nixpkgs;
    system = pkgs.stdenv.hostPlatform.system;
  };

  firewallResults = map (
    n: check "firewall/${n}" renderCheck.${n} "experiments/render-check.nix: ${n} is false"
  ) (builtins.filter (n: n != "ok") (builtins.attrNames renderCheck));

  # Exercise each owning module independently on both sides of the Linux 7.2
  # merge. Only the version fact changes in these evaluation-only fixtures;
  # no synthetic kernel is built or booted.
  kernelModuleResults =
    lib.concatMap
      (
        fixture:
        lib.concatMap
          (
            owner:
            let
              kernelCfg = evalModules [
                owner.module
                {
                  boot.kernelPackages = pkgs.linuxPackages.extend (
                    _: previous: {
                      # NixOS applies kernel.override again for patches/features.
                      # mainline.nix preserves argsOverride through that call;
                      # derivation-level overrideAttrs would lose the fixture version.
                      kernel = previous.kernel.override {
                        argsOverride = {
                          version = fixture.version;
                          modDirVersion = fixture.version;
                        };
                      };
                    }
                  );
                }
              ];
            in
            [
              (check "${owner.name}/${fixture.version}/fixture-kernel-version" (
                kernelCfg.boot.kernelPackages.kernel.version == fixture.version
              ) "fixture resolved to kernel ${kernelCfg.boot.kernelPackages.kernel.version}")
            ]
            ++
              lib.concatMap
                (
                  phase:
                  let
                    selected = phase.modules;
                  in
                  [
                    (check "${owner.name}/${fixture.version}/${phase.name}/nfnetlink" (
                      (lib.elem "nfnetlink" selected) == fixture.standalone
                    ) "unexpected standalone nfnetlink selection: ${builtins.toJSON selected}")
                    (check "${owner.name}/${fixture.version}/${phase.name}/required-modules" (lib.all (
                      module: lib.elem module selected
                    ) owner.required) "lost a firewall prerequisite: ${builtins.toJSON selected}")
                  ]
                )
                [
                  {
                    name = "initrd";
                    modules = kernelCfg.boot.initrd.kernelModules;
                  }
                  {
                    name = "stage2";
                    modules = kernelCfg.boot.kernelModules;
                  }
                ]
          )
          [
            {
              name = "firewall";
              module = nixnetModule;
              required = [
                "af_packet"
                "nf_conntrack"
                "nf_tables"
                "nft_ct"
                "nft_limit"
              ];
            }
            {
              name = "overlay";
              module = overlayModule;
              required = [
                "af_packet"
                "nf_conntrack"
                "nf_tables"
                "nf_nat"
                "nft_chain_nat"
                "nft_masq"
                "tun"
              ];
            }
          ]
      )
      [
        {
          version = "7.1.9";
          standalone = true;
        }
        {
          version = "7.2.4";
          standalone = false;
        }
      ];

  # ---------------------------------------------------------------------
  # qos: what the module RENDERS. The behaviour (latency under load, classes on a tunnel) is
  # proved on booted machines in ./vm; these pin the arithmetic and the text the units run, which
  # is what a reviewer reads from the build host.
  # ---------------------------------------------------------------------
  qosModule = moduleDir + "/qos.nix";
  qosEval =
    extra:
    (evalModules [
      qosModule
      {
        nixnet.qos = {
          enable = true;
          uplink = "eth0";
          rate = lib.mkDefault 1000;
        };
      }
      extra
    ]).nixnet.qos.rendered;
  qosHtb = qosEval { };
  qosCake = qosEval { nixnet.qos.engine = "cake"; };
  qosTiny = qosEval {
    nixnet.qos = {
      rate = 20;
      memoryLimit = 2;
    };
  };
  qosBig = qosEval { nixnet.qos.rate = 4750; };
  qosTrust = qosEval { nixnet.qos.dscp.trustIncoming = true; };
  qosTunnel = qosEval {
    nixnet.qos = {
      tunnels.wg0.rate = 400;
      classes.bulk.match = [
        {
          protocol = "udp";
          sport = [ "20000-30000" ];
          dst = [
            "192.0.2.0/24"
            "2001:db8::/32"
          ];
        }
      ];
    };
  };
  qosCgroup = qosEval {
    nixnet.qos.classes.bulk.match = [ { cgroup = "system.slice/zfs-send.service"; } ];
  };
  # A VXLAN tunnel whose outer packets are re-injected by an ingress redirect (Cilium IPsec).
  qosVxlan = qosEval {
    nixnet.qos = {
      tunnels.cilium_vxlan.vxlanPort = 8472;
      classes.bulk.match = [
        {
          protocol = "tcp";
          dport = [ 22 ];
          dst = [ "192.0.2.0/24" ];
        }
        { cgroup = "system.slice/zfs-send.service"; }
      ];
    };
  };
  qosVxlanForward = lib.head (
    lib.splitString "chain stamp {" (lib.last (lib.splitString "chain classify_fwd {" qosVxlan.nft))
  );
  has = lib.hasInfix;

  qosResults = [
    (check "qos/htb-class-ids-follow-priority" (
      qosHtb.classIds == {
        control = "1:11";
        database = "1:12";
        drbd = "1:13";
        app = "1:14";
        bulk = "1:15";
      }
    ) "classIds: ${builtins.toJSON qosHtb.classIds}")

    # CAKE selects a tin from the priority's minor number, and a HIGHER tin is served first, so
    # rank 1 must take the highest minor. Getting this backwards inverts every priority.
    (check "qos/cake-class-ids-map-onto-the-high-tins" (
      qosCake.classIds == {
        control = "1:8";
        database = "1:7";
        drbd = "1:6";
        app = "1:5";
        bulk = "1:4";
      }
    ) "classIds: ${builtins.toJSON qosCake.classIds}")

    (check "qos/shaper-sits-at-95-percent-of-the-measured-rate"
      (has "htb rate 950000kbit ceil 950000kbit" qosHtb.tc.eth0)
      qosHtb.tc.eth0
    )

    (check "qos/guarantees-follow-the-declared-shares" (
      has "classid 1:11 htb rate 95000kbit" qosHtb.tc.eth0
      && has "classid 1:12 htb rate 285000kbit" qosHtb.tc.eth0
    ) qosHtb.tc.eth0)

    (check "qos/lowest-class-is-the-last-prio"
      (has "classid 1:15 htb rate 95000kbit ceil 950000kbit burst 59375 cburst 59375 prio 4" qosHtb.tc.eth0)
      qosHtb.tc.eth0
    )

    # The 4.56 Gbit CAKE shaper must not split GSO frames (70 percent CPU, 3.7 Gbit/s measured);
    # a slow one must keep splitting (a 64 KiB frame at 20 Mbit/s holds the link for 26 ms).
    (check "qos/cake-splits-gso-only-where-it-pays" (
      has "no-split-gso" qosCake.tc.eth0
      && !(has "no-split-gso"
        (qosEval {
          nixnet.qos.engine = "cake";
          nixnet.qos.rate = 20;
        }).tc.eth0
      )
    ) qosCake.tc.eth0)

    (check "qos/cake-renders-diffserv8-and-the-shaped-rate"
      (has "cake bandwidth 950000kbit diffserv8" qosCake.tc.eth0)
      qosCake.tc.eth0
    )

    (check "qos/the-default-class-catches-the-rest" (has "meta priority set 1:14" qosHtb.nft)
      qosHtb.nft
    )

    # A tiny node: a 20 Mbit uplink with 2 MiB of packet memory per leaf.
    (check "qos/tiny-node-memory-limit" (has "memory_limit 2097152" qosTiny.tc.eth0) qosTiny.tc.eth0)

    (check "qos/slow-uplink-limits-the-gso-frame-for-htb" (has "gso_max_size 3028" qosTiny.tc.eth0)
      qosTiny.tc.eth0
    )

    (check "qos/fast-uplink-leaves-gso-alone" (!(has "gso_max_size" qosBig.tc.eth0)) qosBig.tc.eth0)

    (check "qos/cake-never-touches-gso" (
      !(has "gso_max_size"
        (qosEval {
          nixnet.qos.engine = "cake";
          nixnet.qos.rate = 20;
        }).tc.eth0
      )
    ) "CAKE splits GSO itself")

    (check "qos/dscp-stamp-is-per-class-and-ecn-safe" (
      has "meta priority 1:11 ip dscp set 0x30" qosHtb.nft
      && has "meta priority 1:12 ip6 dscp set 0x12" qosHtb.nft
    ) qosHtb.nft)

    (check "qos/incoming-dscp-reset-unless-trusted" (
      has "meta priority 1:14 ip dscp set 0x0" qosHtb.nft
      && !(has "meta priority 1:14 ip dscp set" qosTrust.nft)
    ) qosTrust.nft)

    (check "qos/never-flushes-the-ruleset" (
      !(has "flush ruleset" qosHtb.nft) && has "delete table inet nixnet-qos" qosHtb.nft
    ) qosHtb.nft)

    # The socket expression is refused by the kernel outside prerouting/input/output; a cgroup
    # rule leaking into the forward chain would make the whole table fail to load.
    (check "qos/cgroup-rules-stay-out-of-the-forward-chain" (
      let
        fwd = lib.last (lib.splitString "chain classify_fwd {" qosCgroup.nft);
        fwdBody = lib.head (lib.splitString "chain stamp {" fwd);
      in
      has "socket cgroupv2 level 2 \"system.slice/zfs-send.service\"" qosCgroup.nft
      && !(has "socket cgroupv2" fwdBody)
    ) qosCgroup.nft)

    (check "qos/slice-cgroups-are-named-as-systemd-nests-them"
      (has "level 3 \"nixnet.slice/nixnet-qos.slice/nixnet-qos-bulk.slice\"" qosHtb.nft)
      qosHtb.nft
    )

    (check "qos/ports-match-either-direction-and-ranges" (
      has "tcp dport { 7788-7999 }" qosHtb.nft && has "tcp sport { 7788-7999 }" qosHtb.nft
    ) qosHtb.nft)

    # A tunnel is shaped on the inner packet with flower filters, one per concrete match and per
    # IP version; a rule naming IPv4 and IPv6 prefixes gives each family its own filter.
    (check "qos/tunnel-filters-fan-out-per-family-and-port" (
      has "tc qdisc replace dev wg0 root handle 1: htb" qosTunnel.tc.wg0
      && has "protocol ip prio 10 flower ip_proto tcp dst_port 2379 classid 1:11" qosTunnel.tc.wg0
      && has "protocol ipv6 prio 11 flower ip_proto tcp dst_port 2379 classid 1:11" qosTunnel.tc.wg0
      && has "protocol ip prio 50 flower ip_proto udp dst_ip 192.0.2.0/24 src_port 20000-30000 classid 1:15" qosTunnel.tc.wg0
      && has "protocol ipv6 prio 51 flower ip_proto udp dst_ip 2001:db8::/32 src_port 20000-30000 classid 1:15" qosTunnel.tc.wg0
    ) qosTunnel.tc.wg0)

    (check "qos/tunnel-keeps-its-own-rate" (has "htb rate 400000kbit ceil 400000kbit" qosTunnel.tc.wg0)
      qosTunnel.tc.wg0
    )

    # QOS-7: the forward hook reads the inner IPv4 header of the VXLAN packets it forwards. Offsets
    # are from the outer UDP header: ethertype at byte 28, version/IHL at 30, protocol at 39, ports
    # at 50 and 52. Both directions and ranges; nothing for rules that name hosts or sockets.
    (check "qos/vxlan-inner-rules-read-the-inner-ports" (
      has "udp dport 8472 @th,224,16 0x0800 @th,240,8 0x45 @th,312,8 6 @th,416,16 { 5432 } counter meta priority set 1:12 return" qosVxlanForward
      && has "@th,400,16 { 5432 } counter meta priority set 1:12 return" qosVxlanForward
      && has "@th,416,16 { 7788-7999 } counter meta priority set 1:13 return" qosVxlanForward
    ) qosVxlanForward)

    (check "qos/vxlan-inner-rules-skip-host-and-socket-rules" (
      let
        inner = lib.filter (has "@th,") (lib.splitString "\n" qosVxlanForward);
      in
      # The bulk rule naming 192.0.2.0/24 still renders as an outer rule; it has no inner twin.
      has "ip daddr { 192.0.2.0/24 } tcp dport { 22 }" qosVxlanForward
      && lib.all (l: !(has "192.0.2" l) && !(has "{ 22 }" l)) inner
      && !(has "socket cgroupv2" qosVxlanForward)
    ) qosVxlanForward)

    # Without the option the rendered ruleset is the one that was deployed before QOS-7.
    (check "qos/vxlan-inner-rules-are-opt-in" (
      !(has "@th," qosHtb.nft) && !(has "@th," qosTunnel.nft)
    ) qosHtb.nft)

    # The class the inner rule assigns is checked in the forward chain only: the output hook sees
    # the label the tunnel device set, and the guard in front of both chains skips labelled packets.
    (check "qos/vxlan-inner-rules-live-in-the-forward-chain-only" (
      let
        out = lib.head (lib.splitString "chain classify_fwd {" qosVxlan.nft);
      in
      !(has "@th," out)
    ) qosVxlan.nft)
  ];

  # ---- nixnet.yggdrasilNg: what the module renders (plain NixOS firewall flavour). The package is a
  # stand-in: nothing here runs the daemon (the two-node VM test and the real binary are separate).
  yggFake = pkgs.runCommand "yggdrasil-ng-stand-in" { } "mkdir -p $out/bin; touch $out/bin/yggdrasil";
  yggCfg = evalModules [
    (moduleDir + "/yggdrasil-ng.nix")
    {
      nixnet.yggdrasilNg = {
        enable = true;
        package = yggFake;
        listen = [ "tcp://192.0.2.5:5351" ];
        peers = [ "tcp://192.0.2.6:5351" ];
        allowedPublicKeys = [ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" ];
        routeMtu."200:aaaa::1" = 1400;
        keyAtLeast = 256;
        expectedPublicKey = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        ingestForward = {
          enable = true;
          address = "192.0.2.11";
          target = "200:bbbb::1";
          allowFrom = [ "10.11.42.0/24" ];
        };
        access = [
          {
            from = [ "2001:db8:1111:2222:3333:4444:5555:6666" ];
            ports = [ 4318 ];
          }
        ];
      };
    }
  ];
  # the same node with the fallback forwarder (ingestForward.fallback)
  yggFbCfg = evalModules [
    (moduleDir + "/yggdrasil-ng.nix")
    {
      nixnet.yggdrasilNg = {
        enable = true;
        package = yggFake;
        peers = [ "tcp://192.0.2.6:5351" ];
        ingestForward = {
          enable = true;
          address = "192.0.2.11";
          target = "200:bbbb::1";
          allowFrom = [ "10.11.42.0/24" ];
          fallback = {
            port = 4319;
            target = "200:cccc::1";
          };
        };
      };
    }
  ];
  yggUnit = yggCfg.systemd.services.yggdrasil-ng;
  yggR = yggCfg.nixnet.yggdrasilNg.rendered;
  yggDeclared = yggR.declared;
  yggRoutes = yggR.routeMtuCmds;
  yggBad = evalModules [
    (moduleDir + "/yggdrasil-ng.nix")
    {
      nixnet.yggdrasilNg = {
        enable = true;
        package = yggFake;
        peers = [ "tcp://192.0.2.6:5351" ];
      };
    }
  ];
  yggHubR =
    (evalModules [
      (moduleDir + "/yggdrasil-ng.nix")
      {
        nixnet.yggdrasilNg = {
          enable = true;
          package = yggFake;
          allowedPublicKeys = [ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" ];
          keyBelow = 16;
        };
      }
    ]).nixnet.yggdrasilNg.rendered;
  yggBadIngest = evalModules [
    (moduleDir + "/yggdrasil-ng.nix")
    {
      nixnet.yggdrasilNg = {
        enable = true;
        package = yggFake;
        allowedPublicKeys = [ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" ];
        ingestForward = {
          enable = true;
          address = "0.0.0.0";
          target = "200:bbbb::1";
          allowFrom = [ "10.11.42.0/24" ];
        };
      };
    }
  ];
  yggDefaultPkgCfg = evalModules [
    (moduleDir + "/yggdrasil-ng.nix")
    {
      nixnet.yggdrasilNg = {
        enable = true;
        allowedPublicKeys = [ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" ];
      };
    }
  ];
  yggQuicCfg = evalModules [
    (moduleDir + "/yggdrasil-ng.nix")
    {
      nixnet.yggdrasilNg = {
        enable = true;
        package = yggFake;
        listen = [
          "tcp://192.0.2.5:5351"
          "quic://192.0.2.5:5352"
        ];
        allowedPublicKeys = [ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" ];
      };
    }
  ];
  yggQuicNixnetFwCfg = evalModules [
    nixnetModule
    (moduleDir + "/yggdrasil-ng.nix")
    {
      networking.firewall.enable = false;
      nixnet.interfaces.eth0.addressing = {
        v4 = "static";
        v6 = "none";
      };
      nixnet.firewall = {
        enable = true;
        management.interfaces = [ "eth0" ];
      };
      nixnet.yggdrasilNg = {
        enable = true;
        package = yggFake;
        listen = [
          "tcp://192.0.2.5:5351"
          "quic://192.0.2.5:5352"
        ];
        allowedPublicKeys = [ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" ];
      };
    }
  ];
  yggCkrGwCfg = evalModules [
    (moduleDir + "/yggdrasil-ng.nix")
    {
      nixnet.yggdrasilNg = {
        enable = true;
        package = yggFake;
        allowedPublicKeys = [ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" ];
        ckr = {
          enable = true;
          addresses = [ "198.51.100.1/24" ];
          gateway = {
            enable = true;
            exitExcluded = [ "192.0.2.0/24" ];
            clients = [
              {
                name = "client-a";
                address = "198.51.100.10";
                ranges = [
                  "203.0.113.0/24"
                  "192.0.2.0/24"
                ];
                masqueradeRanges = [ "203.0.113.0/24" ];
                exitAddress = "198.51.100.20";
              }
            ];
          };
        };
      };
    }
  ];
  yggCkrGwNoCkr = evalModules [
    (moduleDir + "/yggdrasil-ng.nix")
    {
      nixnet.yggdrasilNg = {
        enable = true;
        package = yggFake;
        allowedPublicKeys = [ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" ];
        ckr.gateway = {
          enable = true;
          clients = [
            {
              name = "client-a";
              address = "198.51.100.10";
              ranges = [ "203.0.113.0/24" ];
            }
          ];
        };
      };
    }
  ];
  yggCkrGwBadMasq = evalModules [
    (moduleDir + "/yggdrasil-ng.nix")
    {
      nixnet.yggdrasilNg = {
        enable = true;
        package = yggFake;
        allowedPublicKeys = [ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" ];
        ckr = {
          enable = true;
          gateway = {
            enable = true;
            clients = [
              {
                name = "client-a";
                address = "198.51.100.10";
                ranges = [ "203.0.113.0/24" ];
                masqueradeRanges = [ "192.0.2.0/24" ];
              }
            ];
          };
        };
      };
    }
  ];
  yggCkrGwNixnetFw = evalModules [
    nixnetModule
    (moduleDir + "/yggdrasil-ng.nix")
    {
      networking.firewall.enable = false;
      nixnet.interfaces.eth0.addressing = {
        v4 = "static";
        v6 = "none";
      };
      nixnet.firewall = {
        enable = true;
        management.interfaces = [ "eth0" ];
      };
      nixnet.yggdrasilNg = {
        enable = true;
        package = yggFake;
        allowedPublicKeys = [ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" ];
        ckr = {
          enable = true;
          gateway = {
            enable = true;
            clients = [
              {
                name = "client-a";
                address = "198.51.100.10";
                ranges = [ "203.0.113.0/24" ];
              }
            ];
          };
        };
      };
    }
  ];
  yggSysMgrCfg =
    (lib.evalModules {
      modules = [
        (moduleDir + "/yggdrasil-ng.nix")
        {
          options = {
            system-manager.allowAnyDistro = lib.mkOption {
              type = lib.types.bool;
              default = true;
            };
            systemd.services = lib.mkOption {
              type = lib.types.attrsOf lib.types.anything;
              default = { };
            };
            assertions = lib.mkOption {
              type = lib.types.listOf lib.types.anything;
              default = [ ];
            };
          };
          config = {
            _module.args = {
              inherit pkgs yggdrasilNgPackageFile cyggPackageFile;
            };
            nixnet.yggdrasilNg = {
              enable = true;
              listen = [
                "tcp://192.0.2.5:5351"
                "quic://192.0.2.5:5352"
              ];
              allowedPublicKeys = [ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" ];
            };
          };
        }
      ];
    }).config;
  yggSysMgrMockFwCfg =
    (lib.evalModules {
      modules = [
        (moduleDir + "/yggdrasil-ng.nix")
        {
          options = {
            system-manager.allowAnyDistro = lib.mkOption {
              type = lib.types.bool;
              default = true;
            };
            systemd.services = lib.mkOption {
              type = lib.types.attrsOf lib.types.anything;
              default = { };
            };
            assertions = lib.mkOption {
              type = lib.types.listOf lib.types.anything;
              default = [ ];
            };
            networking.firewall = {
              allowedTCPPorts = lib.mkOption {
                type = lib.types.listOf lib.types.port;
                default = [ ];
              };
              allowedUDPPorts = lib.mkOption {
                type = lib.types.listOf lib.types.port;
                default = [ ];
              };
              extraCommands = lib.mkOption {
                type = lib.types.lines;
                default = "";
              };
              extraStopCommands = lib.mkOption {
                type = lib.types.lines;
                default = "";
              };
            };
          };
          config = {
            _module.args = {
              inherit pkgs yggdrasilNgPackageFile cyggPackageFile;
            };
            nixnet.yggdrasilNg = {
              enable = true;
              listen = [
                "tcp://192.0.2.5:5351"
                "quic://192.0.2.5:5352"
              ];
              allowedPublicKeys = [ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" ];
              access = [
                {
                  from = [ "2001:db8:1111:2222:3333:4444:5555:6666" ];
                  ports = [ 4318 ];
                }
              ];
            };
          };
        }
      ];
    }).config;
  yggResults = [
    (check
      "yggdrasil-ng: the declared key is part of the unit (a change of it restarts the unit) and rendered"
      (
        yggUnit.environment.YGG_EXPECTED_PUBLIC_KEY
        == "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        && yggR.expectedPublicKey == "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
      )
      "the declared key is not in the unit environment"
    )
    (check
      "yggdrasil-ng: the key prefix range is rendered (a non-hub at least 0x0100, a hub below 0x0010)"
      (
        yggR.keyRange == {
          atLeast = 256;
          below = 65536;
        }
        &&
          yggHubR.keyRange == {
            atLeast = 0;
            below = 16;
          }
      )
      "the key range is not rendered as set"
    )
    (check
      "yggdrasil-ng ingestForward: the socket binds the node address only, the target is the mesh address, unbracketed (socket-proxyd splits at the last colon)"
      (
        yggCfg.systemd.sockets.yggdrasil-ingest.listenStreams == [ "192.0.2.11:4318" ]
        && yggR.ingestForward.forwardTo == "200:bbbb::1:4318"
        && lib.hasSuffix "systemd-socket-proxyd 200:bbbb::1:4318" yggCfg.systemd.services.yggdrasil-ingest.serviceConfig.ExecStart
      )
      "the forwarder does not bind only the node address or targets the wrong address"
    )
    (check
      "yggdrasil-ng ingestForward: the firewall admits the pod pools only, to the node address only"
      (lib.hasInfix "iptables -A nixos-fw -s 10.11.42.0/24 -d 192.0.2.11 -p tcp --dport 4318 -j nixos-fw-accept" yggCfg.networking.firewall.extraCommands)
      yggCfg.networking.firewall.extraCommands
    )
    (check
      "yggdrasil-ng ingestForward: without a fallback port no second forwarder exists, and the firewall admits the first port only"
      (
        !(yggCfg.systemd.sockets ? yggdrasil-ingest-fallback)
        && yggR.ingestForward.fallback == { }
        && !(lib.hasInfix "--dport 4319" yggCfg.networking.firewall.extraCommands)
      )
      "a fallback forwarder exists without a fallback port"
    )
    (check
      "yggdrasil-ng ingestForward.fallback: a second socket on the node address and port, forwarding to the fallback target, the same sources admitted"
      (
        yggFbCfg.systemd.sockets.yggdrasil-ingest-fallback.listenStreams == [ "192.0.2.11:4319" ]
        && lib.hasSuffix "systemd-socket-proxyd 200:cccc::1:4318" yggFbCfg.systemd.services.yggdrasil-ingest-fallback.serviceConfig.ExecStart
        && yggFbCfg.nixnet.yggdrasilNg.rendered.ingestForward.fallback.forwardTo == "200:cccc::1:4318"
        && lib.hasInfix "iptables -A nixos-fw -s 10.11.42.0/24 -d 192.0.2.11 -p tcp --dport 4319 -j nixos-fw-accept" yggFbCfg.networking.firewall.extraCommands
        && yggFbCfg.systemd.sockets.yggdrasil-ingest.listenStreams == [ "192.0.2.11:4318" ]
      )
      "the fallback forwarder is not rendered as declared"
    )
    (check "yggdrasil-ng ingestForward: a wildcard bind address is refused by an assertion" (
      builtins.any
      (a: !a.assertion)
      yggBadIngest.assertions
    ) "a wildcard bind address was accepted")
    (check "yggdrasil-ng: CPUWeight 10000, always restarted" (
      yggUnit.serviceConfig.CPUWeight == 10000 && yggUnit.serviceConfig.Restart == "always"
    ) (builtins.toJSON yggUnit.serviceConfig))
    (check "yggdrasil-ng: TCP_NOTSENT_LOWAT 16384 in the environment" (
      yggUnit.environment.YGG_NOTSENT_LOWAT == "16384"
    ) (builtins.toJSON yggUnit.environment))
    (check
      "yggdrasil-ng: closed mesh (top-level empty multicast list, admin on a unix socket only, the allowed key)"
      (
        yggDeclared.multicast_interfaces == [ ]
        && yggDeclared.admin_listen == "unix:///run/yggdrasil-ng/admin.sock"
        &&
          yggDeclared.allowed_public_keys
          == [ "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" ]
        && yggDeclared.if_mtu == 65535
      )
      (builtins.toJSON yggDeclared)
    )
    (check "yggdrasil-ng: the private key never enters the declared config" (
      !(yggDeclared ? private_key)
    ) "private_key found in the store config")
    (check
      "yggdrasil-ng: inbound allows render as source-filtered ip6tables rules, the listener port is opened"
      (
        lib.hasInfix "ip6tables -A nixos-fw -i ygg -s 2001:db8:1111:2222:3333:4444:5555:6666/128 -p tcp --dport 4318 -j nixos-fw-accept" yggCfg.networking.firewall.extraCommands
        && builtins.elem 5351 yggCfg.networking.firewall.allowedTCPPorts
      )
      yggCfg.networking.firewall.extraCommands
    )
    (check "yggdrasil-ng: per-peer route MTU with the matching MSS"
      (lib.hasInfix "route replace 200:aaaa::1/128 dev ygg mtu 1400 advmss 1340" yggRoutes)
      yggRoutes
    )
    (check "yggdrasil-ng: peers without allowedPublicKeys are refused by an assertion" (builtins.any (
      a: !a.assertion
    ) yggBad.assertions) "the open-mesh configuration was accepted")
    (check "yggdrasil-ng: default release packages come from _module.args" (
      yggDefaultPkgCfg.nixnet.yggdrasilNg.package.pname == "yggdrasil-ng-corbet"
      && yggDefaultPkgCfg.nixnet.yggdrasilNg.failover.package.pname == "cygg"
    ) "unexpected default package pnames")
    (check "yggdrasil-ng: quic listener opens UDP port on plain NixOS firewall" (
      builtins.elem 5352 yggQuicCfg.networking.firewall.allowedUDPPorts
      && builtins.elem 5351 yggQuicCfg.networking.firewall.allowedTCPPorts
      && !(builtins.elem 5352 yggQuicCfg.networking.firewall.allowedTCPPorts)
      && yggQuicCfg.nixnet.yggdrasilNg.rendered.listenPorts == [ 5351 ]
      && yggQuicCfg.nixnet.yggdrasilNg.rendered.listenUdpPorts == [ 5352 ]
    ) (builtins.toJSON yggQuicCfg.networking.firewall.allowedUDPPorts))
    (check "yggdrasil-ng: quic listener opens UDP port on nixnet.firewall" (
      builtins.all (a: a.assertion) yggQuicNixnetFwCfg.assertions
      && builtins.any (
        r: r.protocol == "udp" && r.ports == [ 5352 ] && r.comment == "yggdrasil-ng peer listener (quic)"
      ) yggQuicNixnetFwCfg.nixnet.firewall.allow
    ) (builtins.toJSON yggQuicNixnetFwCfg.nixnet.firewall.allow))
    (check
      "yggdrasil-ng ckr.gateway: renders input, forward, exit, NAT, and teardown rules without masquerading non-masqueraded ranges"
      (
        let
          up = yggCkrGwCfg.networking.firewall.extraCommands;
          down = yggCkrGwCfg.networking.firewall.extraStopCommands;
        in
        builtins.all (a: a.assertion) yggCkrGwCfg.assertions
        &&
          yggCkrGwCfg.nixnet.yggdrasilNg.rendered.ckrGateway == {
            enable = true;
            clientCount = 1;
          }
        && lib.hasInfix "iptables -A nixos-fw -i ygg -s 198.51.100.10/32 -j nixos-fw-accept -m comment --comment 'ygg ckr client client-a'" up
        && lib.hasInfix "iptables -N nixos-fw-ygg-fwd 2>/dev/null || true" up
        && lib.hasInfix "iptables -F nixos-fw-ygg-fwd" up
        && lib.hasInfix "iptables -t nat -N nixos-fw-ygg-masq 2>/dev/null || true" up
        && lib.hasInfix "iptables -t nat -F nixos-fw-ygg-masq" up
        && lib.hasInfix "iptables -A nixos-fw-ygg-fwd -i ygg -s 198.51.100.10/32 -d 203.0.113.0/24 -j ACCEPT -m comment --comment 'ygg ckr client client-a'" up
        && lib.hasInfix "iptables -A nixos-fw-ygg-fwd -i ygg -s 198.51.100.10/32 -d 192.0.2.0/24 -j ACCEPT -m comment --comment 'ygg ckr client client-a'" up
        && lib.hasInfix "iptables -A nixos-fw-ygg-fwd -o ygg -d 198.51.100.10/32 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT -m comment --comment 'ygg ckr client client-a'" up
        && lib.hasInfix "iptables -A nixos-fw-ygg-fwd -i ygg -s 198.51.100.20/32 -d 192.0.2.0/24 -j DROP -m comment --comment 'ygg ckr exit client-a: not into 192.0.2.0/24'" up
        && lib.hasInfix "iptables -A nixos-fw-ygg-fwd -i ygg -o ygg -s 198.51.100.20/32 -j DROP -m comment --comment 'ygg ckr exit client-a: not back into the mesh'" up
        && lib.hasInfix "iptables -A nixos-fw-ygg-fwd -i ygg -s 198.51.100.20/32 -j ACCEPT -m comment --comment 'ygg ckr exit client-a'" up
        && lib.hasInfix "iptables -A nixos-fw-ygg-fwd -o ygg -d 198.51.100.20/32 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT -m comment --comment 'ygg ckr exit client-a'" up
        && lib.hasInfix "iptables -A nixos-fw-ygg-fwd -o ygg -d 198.51.100.20/32 -j DROP -m comment --comment 'ygg ckr exit client-a: nothing opens a connection towards the namespace'" up
        && lib.hasInfix "iptables -A nixos-fw-ygg-fwd -i ygg -j DROP -m comment --comment 'ygg: nothing else from the mesh is forwarded'" up
        && lib.hasInfix "iptables -t nat -A nixos-fw-ygg-masq -s 198.51.100.10/32 -d 203.0.113.0/24 ! -o ygg -j MASQUERADE -m comment --comment 'ygg ckr client client-a'" up
        && !(lib.hasInfix "-s 198.51.100.10/32 -d 192.0.2.0/24 ! -o ygg -j MASQUERADE" up)
        && lib.hasInfix "iptables -t nat -A nixos-fw-ygg-masq -s 198.51.100.20/32 ! -o ygg -j MASQUERADE -m comment --comment 'ygg ckr exit client-a'" up
        && lib.hasInfix "iptables -D FORWARD -j nixos-fw-ygg-fwd 2>/dev/null || true" up
        && lib.hasInfix "iptables -I FORWARD 1 -j nixos-fw-ygg-fwd" up
        && lib.hasInfix "iptables -t nat -D POSTROUTING -j nixos-fw-ygg-masq 2>/dev/null || true" up
        && lib.hasInfix "iptables -t nat -I POSTROUTING 1 -j nixos-fw-ygg-masq" up
        && lib.hasInfix "iptables -D nixos-fw -i ygg -s 198.51.100.10/32 -j nixos-fw-accept -m comment --comment 'ygg ckr client client-a' 2>/dev/null || true" down
        && lib.hasInfix "iptables -D FORWARD -j nixos-fw-ygg-fwd 2>/dev/null || true" down
        && lib.hasInfix "iptables -F nixos-fw-ygg-fwd 2>/dev/null || true" down
        && lib.hasInfix "iptables -X nixos-fw-ygg-fwd 2>/dev/null || true" down
        && lib.hasInfix "iptables -t nat -D POSTROUTING -j nixos-fw-ygg-masq 2>/dev/null || true" down
        && lib.hasInfix "iptables -t nat -F nixos-fw-ygg-masq 2>/dev/null || true" down
        && lib.hasInfix "iptables -t nat -X nixos-fw-ygg-masq 2>/dev/null || true" down
      )
      "${yggCkrGwCfg.networking.firewall.extraCommands}\n---\n${yggCkrGwCfg.networking.firewall.extraStopCommands}"
    )
    (check "yggdrasil-ng ckr.gateway: refuses ckr.enable = false" (builtins.any (
      a: !a.assertion
    ) yggCkrGwNoCkr.assertions) "ckr.gateway without ckr.enable was accepted")
    (check "yggdrasil-ng ckr.gateway: refuses masqueradeRanges outside ranges" (builtins.any (
      a: !a.assertion
    ) yggCkrGwBadMasq.assertions) "masqueradeRanges outside ranges was accepted")
    (check "yggdrasil-ng ckr.gateway: refuses nixnet.firewall backend" (builtins.any (
      a: !a.assertion
    ) yggCkrGwNixnetFw.assertions) "ckr.gateway with nixnet.firewall was accepted")
    (check "yggdrasil-ng: evaluates under minimal system-manager stub with default release package" (
      builtins.all (a: a.assertion) yggSysMgrCfg.assertions
      && yggSysMgrCfg.nixnet.yggdrasilNg.package.pname == "yggdrasil-ng-corbet"
      && lib.hasSuffix "/bin/yggdrasil -c /run/yggdrasil-ng/node.toml -l warn" yggSysMgrCfg.systemd.services.yggdrasil-ng.serviceConfig.ExecStart
    ) yggSysMgrCfg.systemd.services.yggdrasil-ng.serviceConfig.ExecStart)
    (check "yggdrasil-ng: never writes to system-manager mock networking.firewall" (
      builtins.all (a: a.assertion) yggSysMgrMockFwCfg.assertions
      && yggSysMgrMockFwCfg.networking.firewall.allowedTCPPorts == [ ]
      && yggSysMgrMockFwCfg.networking.firewall.allowedUDPPorts == [ ]
      && yggSysMgrMockFwCfg.networking.firewall.extraCommands == ""
    ) (builtins.toJSON yggSysMgrMockFwCfg.networking.firewall))
  ];

  # ---- nixnet.netEvents: what the module renders on NixOS and system-manager.
  neteventsFake = pkgs.runCommand "netevents-stand-in" { } ''
    mkdir -p $out/bin
    printf '#!/bin/sh\nexit 0\n' > $out/bin/netevents
    chmod +x $out/bin/netevents
  '';
  netEventsDisabledCfg = evalModules [ (moduleDir + "/net-events.nix") ];
  netEventsEmptyJobsCfg = evalModules [
    (moduleDir + "/net-events.nix")
    {
      nixnet.netEvents = {
        enable = true;
        package = neteventsFake;
        jobs = { };
      };
    }
  ];
  netEventsCfg = evalModules [
    (moduleDir + "/net-events.nix")
    {
      nixnet.netEvents = {
        enable = true;
        package = neteventsFake;
        serviceName = "custom-net-events";
        afterUnits = [ "example-undo.service" ];
        ignoreDevices = [ "wg0" ];
        jobs = {
          "example-routes.service" = [
            "link wg0"
            "uplink-addr"
          ];
        };
      };
    }
  ];
  netEventsBadNameCfg = evalModules [
    (moduleDir + "/net-events.nix")
    {
      nixnet.netEvents = {
        enable = true;
        package = neteventsFake;
        serviceName = "bad.service";
      };
    }
  ];
  netEventsBadPatternCfg = evalModules [
    (moduleDir + "/net-events.nix")
    {
      nixnet.netEvents = {
        enable = true;
        package = neteventsFake;
        jobs."example-routes.service" = [ "" ];
      };
    }
  ];
  netEventsSysMgrCfg =
    (lib.evalModules {
      modules = [
        (moduleDir + "/net-events.nix")
        {
          options = {
            system-manager.allowAnyDistro = lib.mkOption {
              type = lib.types.bool;
              default = true;
            };
            systemd.services = lib.mkOption {
              type = lib.types.attrsOf lib.types.anything;
              default = { };
            };
            assertions = lib.mkOption {
              type = lib.types.listOf lib.types.anything;
              default = [ ];
            };
          };
          config = {
            _module.args = {
              inherit pkgs;
            };
            nixnet.netEvents = {
              enable = true;
              package = neteventsFake;
              jobs."example-routes.service" = [ "uplink-addr" ];
            };
          };
        }
      ];
    }).config;
  netEventsSvc = netEventsCfg.systemd.services.custom-net-events;
  netEventsResults = [
    (check "net-events/disabled-without-package-defines-no-service" (
      !(netEventsDisabledCfg.systemd.services ? nixnet-net-events)
    ) "unexpected nixnet-net-events service when disabled")
    (check "net-events/empty-jobs-exposes-until-current-only" (
      lib.hasSuffix "/bin/nixnet-net-events-until-current" netEventsEmptyJobsCfg.nixnet.netEvents.untilCurrent
      && !(netEventsEmptyJobsCfg.systemd.services ? nixnet-net-events)
      && netEventsEmptyJobsCfg.nixnet.netEvents.rendered.active == false
    ) "empty jobs did not suppress the listener service or omitted untilCurrent")
    (check "net-events/custom-config-renders-service-and-patterns"
      (
        (netEventsSvc.serviceConfig.Type or null) == "simple"
        && (netEventsSvc.serviceConfig.Restart or null) == "always"
        && netEventsSvc.after == [ "example-undo.service" ]
        && netEventsSvc.wantedBy == [ "multi-user.target" ]
        && (netEventsSvc.environment or { }) ? NET_EVENTS_PATTERNS
        && netEventsSvc.environment.NET_EVENTS_PATTERNS != ""
        && lib.hasSuffix "/bin/custom-net-events run" (netEventsSvc.serviceConfig.ExecStart or "")
        &&
          netEventsCfg.nixnet.netEvents.rendered.patternsText
          == "example-routes.service\tlink\twg0\nexample-routes.service\tuplink-addr\t\n"
        && netEventsCfg.nixnet.netEvents.rendered.untilFlags == "until-current --ignore-dev wg0 --"
        && lib.hasSuffix "/bin/custom-net-events-until-current" netEventsCfg.nixnet.netEvents.untilCurrent
        && netEventsCfg.nixnet.netEvents.rendered.active == true
      )
      "rendered: ${builtins.toJSON netEventsCfg.nixnet.netEvents.rendered}, serviceConfig: ${builtins.toJSON netEventsSvc.serviceConfig}"
    )
    (check "net-events/invalid-service-name-fails-assertion" (builtins.any (
      a: !a.assertion
    ) netEventsBadNameCfg.assertions) "serviceName ending in .service was accepted")
    (check "net-events/empty-pattern-fails-assertion" (builtins.any (
      a: !a.assertion
    ) netEventsBadPatternCfg.assertions) "empty pattern string was accepted")
    (check "net-events/system-manager-defaults-wanted-by" (
      builtins.all (a: a.assertion) netEventsSysMgrCfg.assertions
      && netEventsSysMgrCfg.nixnet.netEvents.wantedBy == [ "system-manager.target" ]
      && netEventsSysMgrCfg.systemd.services.nixnet-net-events.wantedBy == [ "system-manager.target" ]
    ) "system-manager wantedBy: ${builtins.toJSON netEventsSysMgrCfg.nixnet.netEvents.wantedBy}")
  ];

  # ---- nixnet.firewallAtomicReload: atomic iptables reload wiring.
  # The fwreload package is a stand-in: nothing here executes it; these
  # checks pin the rendered unit wiring and the per-family stock reload
  # script the unit falls back to.
  fwreloadFake =
    pkgs.runCommand "fwreload-stand-in" { }
      "mkdir -p $out/bin; printf '#!/bin/sh\\nexit 0\\n' > $out/bin/fwreload; chmod +x $out/bin/fwreload";
  firewallAtomicReloadEval =
    extra:
    evalModules [
      (moduleDir + "/firewall-atomic-reload.nix")
      extra
    ];
  firewallAtomicReloadActive = firewallAtomicReloadEval {
    nixnet.firewallAtomicReload = {
      enable = true;
      package = fwreloadFake;
    };
    networking = {
      firewall.enable = true;
      nftables.enable = false;
      enableIPv6 = true;
    };
  };
  firewallAtomicReloadActiveV4 = firewallAtomicReloadEval {
    nixnet.firewallAtomicReload = {
      enable = true;
      package = fwreloadFake;
    };
    networking = {
      firewall.enable = true;
      nftables.enable = false;
      enableIPv6 = false;
    };
  };
  firewallAtomicReloadNftables = firewallAtomicReloadEval {
    nixnet.firewallAtomicReload = {
      enable = true;
      package = fwreloadFake;
    };
    networking = {
      firewall.enable = true;
      nftables.enable = true;
    };
  };
  firewallAtomicReloadDisabled = firewallAtomicReloadEval { };
  firewallSvc = firewallAtomicReloadActive.systemd.services.firewall;
  firewallSvcV4 = firewallAtomicReloadActiveV4.systemd.services.firewall;
  fwEnv = firewallSvc.environment or { };
  firewallAtomicReloadResults = [
    (check "firewall-atomic-reload/active-renders"
      (
        firewallAtomicReloadActive.nixnet.firewallAtomicReload.rendered.active == true
        && firewallAtomicReloadActive.nixnet.firewallAtomicReload.rendered.enableIPv6 == true
        && lib.hasPrefix "@${fwreloadFake}/bin/fwreload firewall-reload " (
          firewallSvc.serviceConfig.ExecReload or ""
        )
      )
      "rendered: ${builtins.toJSON firewallAtomicReloadActive.nixnet.firewallAtomicReload.rendered}, ExecReload: ${
        builtins.toJSON (firewallSvc.serviceConfig.ExecReload or null)
      }"
    )

    (check "firewall-atomic-reload/active-environment-and-path" (
      lib.hasSuffix "/bin/iptables-save" (fwEnv.IPTABLES_SAVE or "")
      && lib.hasSuffix "/bin/ip6tables-save" (fwEnv.IP6TABLES_SAVE or "")
      && lib.hasSuffix "/bin/iptables-restore" (fwEnv.IPTABLES_RESTORE or "")
      && lib.hasSuffix "/bin/ip6tables-restore" (fwEnv.IP6TABLES_RESTORE or "")
      && lib.hasSuffix "/bin/unshare" (fwEnv.UNSHARE or "")
      && lib.hasSuffix "/bin/systemctl" (fwEnv.SYSTEMCTL or "")
      && lib.elem pkgs.util-linux (firewallSvc.path or [ ])
      && !(lib.elem pkgs.gawk (firewallSvc.path or [ ]))
    ) "environment: ${builtins.toJSON fwEnv}, path: ${builtins.toJSON (firewallSvc.path or null)}")

    (check "firewall-atomic-reload/active-ipv4-only"
      (
        firewallAtomicReloadActiveV4.nixnet.firewallAtomicReload.rendered.active == true
        && firewallAtomicReloadActiveV4.nixnet.firewallAtomicReload.rendered.enableIPv6 == false
        && lib.hasPrefix "@${fwreloadFake}/bin/fwreload firewall-reload " (
          firewallSvcV4.serviceConfig.ExecReload or ""
        )
      )
      "rendered: ${builtins.toJSON firewallAtomicReloadActiveV4.nixnet.firewallAtomicReload.rendered}, ExecReload: ${
        builtins.toJSON (firewallSvcV4.serviceConfig.ExecReload or null)
      }"
    )

    (check "firewall-atomic-reload/inactive-on-nftables"
      (
        firewallAtomicReloadNftables.nixnet.firewallAtomicReload.rendered.active == false
        && !(lib.hasInfix "fwreload" (
          firewallAtomicReloadNftables.systemd.services.firewall.serviceConfig.ExecReload or ""
        ))
      )
      "rendered: ${builtins.toJSON firewallAtomicReloadNftables.nixnet.firewallAtomicReload.rendered}, ExecReload: ${
        builtins.toJSON (
          firewallAtomicReloadNftables.systemd.services.firewall.serviceConfig.ExecReload or null
        )
      }"
    )

    (check "firewall-atomic-reload/inactive-when-disabled-without-package"
      (
        firewallAtomicReloadDisabled.nixnet.firewallAtomicReload.rendered.active == false
        && !(lib.hasInfix "fwreload" (
          firewallAtomicReloadDisabled.systemd.services.firewall.serviceConfig.ExecReload or ""
        ))
      )
      "rendered: ${builtins.toJSON firewallAtomicReloadDisabled.nixnet.firewallAtomicReload.rendered}, ExecReload: ${
        builtins.toJSON (
          firewallAtomicReloadDisabled.systemd.services.firewall.serviceConfig.ExecReload or null
        )
      }"
    )
  ];

  allResults =
    kernelModuleResults
    ++ results
    ++ meshGatewayResults
    ++ overlayResults
    ++ overlayV4OnlyResults
    ++ accessModelResults
    ++ ingressResults
    ++ sourceResults
    ++ firewallResults
    ++ qosResults
    ++ yggResults
    ++ netEventsResults
    ++ firewallAtomicReloadResults;

  failed = builtins.filter (r: !r.ok) allResults;

  report = lib.concatMapStringsSep "\n" (r: "  - ${r.name}: ${r.detail}") failed;

  # Constructing this derivation depends on `passedCount`, which forces
  # `results` (and therefore every `check` assertion above) even if
  # nothing else ever reads the attribute -- so the checks really do run,
  # not just get defined.
  #
  # The throw is scoped to THIS attribute, deliberately. It used to sit at
  # the file's top level, where one failing eval assertion aborted
  # evaluation of the whole checks output -- including the VM tests, which
  # then reported nothing at all about a machine that may well have been
  # fine. A failing check should cost you that check.
  evalChecks =
    if failed != [ ] then
      throw ''
        nixnet eval-checks FAILED (${toString (builtins.length failed)}/${toString (builtins.length allResults)}):
        ${report}
      ''
    else
      pkgs.runCommand "nixnet-eval-checks" { passedCount = toString (builtins.length allResults); } ''
        echo "all $passedCount nixnet eval checks passed"
        touch $out
      '';

  vm = import ./vm {
    inherit
      pkgs
      nixpkgs
      moduleDir
      nixnetPackageFile
      cyggPackage
      ;
  };
in
{
  # What a CI run builds. No virtual machine in here.
  gating = {
    eval-checks = evalChecks;

    stunnel-image = import ./stunnel-image.nix { inherit pkgs stunnelImage; };

    net-events = import ./net-events.nix { inherit pkgs evalModules moduleDir; };

    # TEST-1: the id sets on both sides of the contract, compared. Fed the
    # behaviour ids the VM tests actually claim, so a test that is deleted or
    # renamed shows up here as an unwaived behaviour rather than as silence.
    behaviour-coverage = import ./coverage.nix {
      inherit pkgs;
      behaviorsFile = ../BEHAVIORS.md;
      inherit (vm) covered;
    };
  }
  # the sets of ./vm that boot no machine
  // vm.gating;

  # The tests that start virtual machines, by their `vm-` name and by the behaviour ids they claim.
  inherit (vm) onDemand;
}
