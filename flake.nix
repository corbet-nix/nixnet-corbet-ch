# SPDX-License-Identifier: MIT OR Apache-2.0
{
  description = "Provider-agnostic transport failover: a health-checked, hysteresis-damped best-path publisher for both remote peers (LAN/overlay-VPN/...) and local uplinks (wired/wireless/cellular/...), plus resident-daemon health watchdogs (NetBird, Cloudflare Tunnel) for any declaratively-managed network connection that can fail and needs non-interactive recovery -- plus the networking mechanism itself: a NetBird overlay client/routing-peer, an embed multi-peer mesh gateway, NetBird ACL group reconciliation, a declared NetBird access-model (groups/directional policies/route distribution) audited against the live account, Cloudflare Tunnel ingress provisioning, and a split-horizon in-cluster proxy/DNS config generator.";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # The code of nixnet (nixnetd, nixnetctl) lives in its own repository; this one declares how it is configured and run.
    cnwk = {
      url = "git+https://forge.corbet.ch/corbet-libre/cnwk.git";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # the gateway failover agent. LOCAL PATH on this branch: replace it by the forge URL once the repository exists
    cygg = {
      url = "git+file:///tmp/claude-1000/-home-richc/2d9ec6db-a637-4eb5-a9fb-21b6e5989ec8/scratchpad/cygg";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      cnwk,
      cygg,
    }:
    let
      lib = nixpkgs.lib;
      supportedSystems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = lib.genAttrs supportedSystems;
      pkgsFor = system: import nixpkgs { inherit system; };
    in
    {
      # ---------------------------------------------------------------
      # The generic engine. `nixosModules.default = nixosModules.core` so
      # a bare `imports = [ inputs.nixnet.nixosModules.default ]` gets
      # the peer+uplink engine with zero providers — providers are opt-in
      # additional imports.
      # ---------------------------------------------------------------
      nixosModules.core = {
        imports = [ ./modules/core.nix ];
        # the daemon's build, from the cnwk input: called with the host's own pkgs (modules/core.nix `nixnet.package` default)
        _module.args.nixnetPackageFile = cnwk + "/package.nix";
      };
      nixosModules.default = self.nixosModules.core;
      nixosModules.netbird-provider = ./modules/netbird-provider.nix;

      # BPF-based runtime transport tuning. NixOS owns this upstream service;
      # foreign system-manager hosts receive only package names through the
      # separate backend catalogue below.
      nixosModules.bpftune = ./modules/bpftune.nix;

      # Declarative traffic classes on a shaped uplink (and on tunnel devices): the
      # latency-critical class keeps its latency while bulk traffic saturates the
      # link. NixOS-only; imports no other nixnet module. See docs/qos.md.
      nixosModules.qos = ./modules/qos.nix;

      # cloudflared-provider: NOT a peer/uplink transport contributor (see
      # its own header comment) -- a standalone resident-daemon health
      # watchdog reusing netbird-provider's drift-check/reprovision
      # pattern. Does not require nixosModules.core to be imported at all.
      nixosModules.cloudflared-provider = ./modules/cloudflared-provider.nix;

      # ---------------------------------------------------------------
      # The networking-ownership modules: none of these contribute a
      # peer/uplink transport and none require nixosModules.core
      # -- they provision/manage the underlying network connections
      # themselves (a NetBird overlay client, an embed multi-peer gateway, an
      # ACL group reconciler, a Cloudflare Tunnel) rather than health-checking
      # an address someone else already brought up. The FIVE immediately below
      # are NixOS-only for now (each uses at least one primitive --
      # boot.kernel.sysctl, networking.firewall.extraCommands, or upstream
      # services.cloudflared -- outside system-manager's smaller option surface;
      # see core.nix's own header for that boundary). `wireguard` and
      # `wireless`, which follow them, are NOT: both are exported for
      # system-manager as well, and for `wireless` that is the primary plane.
      nixosModules.overlay = ./modules/overlay.nix;
      nixosModules.mesh-gateway = ./modules/mesh-gateway.nix;
      nixosModules.netbird-group-reconcile = ./modules/netbird-group-reconcile.nix;
      nixosModules.netbird-access-model = ./modules/netbird-access-model.nix;
      nixosModules.ingress = ./modules/ingress.nix;

      # Authenticated private dual-stack transit. This transports both address
      # families over WireGuard; it never performs address translation.
      nixosModules.wireguard = ./modules/wireguard.nix;

      # A node of a closed Yggdrasil-ng mesh (own interface, key generated at first start,
      # inbound default deny with declared allows). Dual stack next to any other overlay.
      nixosModules.yggdrasil-ng = ./modules/yggdrasil-ng.nix;

      # The radios a host has, the networks it may join, and which of them stays
      # powered. Renders NetworkManager profiles whose key is assembled at
      # activation from a runtime path -- never from the store.
      nixosModules.wireless = ./modules/wireless.nix;

      # ---------------------------------------------------------------
      # Same files, rendered onto system-manager's smaller option surface
      # instead of a real NixOS rebuild (see the README's "Non-NixOS hosts
      # (via `system-manager`)" section). nixnet only ever
      # touches environment.etc, systemd.services/timers/paths, and a
      # rendered JSON config — none of the primitives system-manager
      # categorically can't reach (no boot.kernel.sysctl, no kernel
      # command-line parameters).
      # ---------------------------------------------------------------
      systemManagerModules.core = {
        imports = [ ./modules/core.nix ];
        _module.args.nixnetPackageFile = cnwk + "/package.nix";
      };
      systemManagerModules.default = self.systemManagerModules.core;
      systemManagerModules.cloudflared-provider = ./modules/cloudflared-provider.nix;
      systemManagerModules.backend = ./modules/backend.nix;
      systemManagerModules.wireguard = ./modules/wireguard.nix;
      # The host this module was written for is a foreign distro applying config
      # with system-manager, so this is not a courtesy export: it is the primary
      # plane. `nixnet.backend.networkManager`/`.modemManager` name the distro
      # packages; this module writes the profiles and the ranking.
      systemManagerModules.wireless = ./modules/wireless.nix;

      packages = forAllSystems (system: {
        nixnet = (pkgsFor system).callPackage (cnwk + "/package.nix") { };
        default = self.packages.${system}.nixnet;
        # The Yggdrasil-ng mesh router and library-mode proxy (our patched branch);
        # the static variant (musl) runs on a host with an old glibc and no Nix.
        yggdrasil-ng = (pkgsFor system).callPackage ./pkgs/yggdrasil-ng/package.nix { };
        yggdrasil-ng-static = (pkgsFor system).pkgsStatic.callPackage ./pkgs/yggdrasil-ng/package.nix { };
      });

      # Pure functions, not NixOS modules -- called from a consumer's own
      # flake `outputs` or host config `let`, the same way `nixpkgs.lib`
      # itself is consumed. See lib/svc-proxy-config.nix's own header for
      # the full contract.
      lib.svcProxyConfig = import ./lib/svc-proxy-config.nix;

      # Two kinds of check, both in ./checks: eval-time assertions on
      # rendered module values, and VM tests (./checks/vm) that boot
      # machines and assert on kernel state -- `ip addr`, `nft list
      # table`, /proc counters, the published file, unit state, and
      # reachability from a SECOND node. The second kind exists because
      # every sharp bug in this repo's history reached production on a
      # layer where a bug means the machine is unreachable and therefore
      # unfixable remotely, and none of them were expressible as a
      # rendered-value comparison.
      #
      # VM tests need /dev/kvm to run in reasonable time; without it qemu
      # falls back to emulation rather than failing, so a CI runner
      # without nested virtualisation makes this output slow, not wrong.
      checks = forAllSystems (
        system:
        import ./checks {
          pkgs = pkgsFor system;
          nixpkgs = nixpkgs.outPath;
          nixnetModule = ./modules/core.nix;
          nixnetPackageFile = cnwk + "/package.nix";
          cyggPackage = cygg.packages.${system}.default;
          meshGatewayModule = ./modules/mesh-gateway.nix;
          overlayModule = ./modules/overlay.nix;
          # The directory, not one path per module: the VM tests declare
          # which modules they need by FILE NAME and probe for them, so a
          # test written against the firewall fold-in (rebuild decision 5)
          # fails by name -- "modules/firewall.nix does not exist" -- rather
          # than aborting evaluation of every other check on a missing
          # import.
          moduleDir = ./modules;
        }
      );

      formatter = forAllSystems (system: (pkgsFor system).nixfmt-rfc-style);
    };
}
