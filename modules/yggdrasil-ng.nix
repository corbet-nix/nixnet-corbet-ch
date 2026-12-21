# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/yggdrasil-ng.nix
#
# nixnet.yggdrasilNg: turn THIS host into a node of a CLOSED Yggdrasil-ng mesh,
# next to whatever other overlay it runs (it only carries traffic addressed to
# 200::/7, so existing routes and DNS are untouched).
#
# What it declares:
#   * the node daemon as a systemd unit with a TUN interface (`interface`,
#     MTU `mtu`), at a high CPU weight (a standing queue behind a busy CPU is
#     the cost the measurements found on busy hosts) and with
#     TCP_NOTSENT_LOWAT on its peer sockets (bounds the unsent queue of the outer
#     TCP link on slow uplinks);
#   * the node key: generated at first start into the root-only state directory
#     (like an SSH host key), never in the store; the public key and the node's
#     address are written to `${stateDir}/public` for the operator to read;
#   * a closed mesh: only `allowedPublicKeys` may peer, no multicast discovery,
#     the admin API on a root-only unix socket (no TCP listener);
#   * the inbound policy on the mesh interface: default deny, plus `access`
#     entries (source addresses, protocol, ports), rendered into nixnet.firewall
#     when that is enabled, else into the NixOS firewall's iptables chain;
#   * optionally a lower route MTU towards given peers (`routeMtu`), for slow links.
#
# The daemon and failover agent default to the published release packages
# wired by `nixosModules.yggdrasil-ng` and `systemManagerModules.yggdrasil-ng`
# (override `package` / `failover.package` explicitly, or supply them via an overlay).
{
  config,
  lib,
  options,
  pkgs,
  ...
}:
let
  cfg = config.nixnet.yggdrasilNg;
  tl = import ../lib/tooling.nix { inherit lib; };
  yggdrasilNgPackageFile = config._module.args.yggdrasilNgPackageFile or null;
  cyggPackageFile = config._module.args.cyggPackageFile or null;
  defaultYggPackage =
    if yggdrasilNgPackageFile != null then
      pkgs.callPackage yggdrasilNgPackageFile { }
    else
      pkgs.yggdrasil-ng
        or (throw "nixnet.yggdrasilNg.package: set it, or import inputs.nixnet.nixosModules.yggdrasil-ng / systemManagerModules.yggdrasil-ng");
  defaultCyggPackage =
    if cyggPackageFile != null then
      pkgs.callPackage cyggPackageFile { }
    else
      pkgs.cygg
        or (throw "nixnet.yggdrasilNg.failover.package: set it, or import inputs.nixnet.nixosModules.yggdrasil-ng / systemManagerModules.yggdrasil-ng");
  ingest = cfg.ingestForward;
  # the second forwarder (ingestForward.fallback), when its port is set
  fb = if ingest.enable && ingest.fallback.port != null then ingest.fallback else null;
  fbPorts = lib.optional (fb != null) fb.port;
  toml = pkgs.formats.toml { };

  # Everything of the node's configuration except the private key (added at start).
  declaredAttrs = {
    peers = cfg.peers;
    listen = cfg.listen;
    allowed_public_keys = cfg.allowedPublicKeys;
    if_name = cfg.interface;
    if_mtu = cfg.mtu;
    # no multicast discovery; MUST be a top-level key, or the default (all interfaces) applies
    multicast_interfaces = [ ];
    # root-only unix socket (mode 0600 in a 0700 runtime directory), no TCP listener
    admin_listen = "unix://${runDir}/admin.sock";
  }
  // lib.optionalAttrs (cfg.groupPassword != null) { group_password = cfg.groupPassword; }
  // lib.optionalAttrs cfg.ckr.enable {
    # crypto-key routing: IPv4/IPv6 networks behind a peer (key -> subnets); the TUN also carries these addresses
    tunnel_routing = {
      enable = true;
      yggdrasil_routing = true;
      install_system_routes = cfg.ckr.installSystemRoutes;
      ip_addresses = cfg.ckr.addresses;
      remote_subnets = cfg.ckr.remoteSubnets;
    };
  };
  declared = toml.generate "yggdrasil-ng-declared.toml" declaredAttrs;

  identity = "${cfg.stateDir}/identity.toml";
  runDir = "/run/yggdrasil-ng";

  # first start: generate the identity (private key) once; every start: render the
  # runtime config = the private key + the declared options, and publish the public side.
  prepare = pkgs.writeShellScript "yggdrasil-ng-prepare" ''
    set -eu
    umask 077
    # The spanning-tree root is the node with the LOWEST public key: hubs are generated below `keyBelow`, every other node at or
    # above `keyAtLeast` (both bound the first 16 bits of the public key), so the root is always a hub. Applied when the key is generated.
    keyprefix() { v=$(grep -m1 '^private_key' "$1" | ${pkgs.gnused}/bin/sed 's/.*"\(.*\)".*/\1/' | ${pkgs.coreutils}/bin/cut -c65-68); echo $((16#$v)); }
    if [ ! -s ${identity} ]; then
      tries=0
      while :; do
        ${cfg.package}/bin/yggdrasil -g ${identity}.new >/dev/null 2>&1
        v=$(keyprefix ${identity}.new)
        if [ "$v" -ge ${toString cfg.keyAtLeast} ] && [ "$v" -lt ${toString cfg.keyBelow} ]; then break; fi
        tries=$((tries + 1))
        [ "$tries" -lt 2000000 ] || { echo "no key in the range [${toString cfg.keyAtLeast}, ${toString cfg.keyBelow}) after $tries tries" >&2; exit 1; }
      done
      mv ${identity}.new ${identity}
    fi
    v=$(keyprefix ${identity})
    if [ "$v" -lt ${toString cfg.keyAtLeast} ] || [ "$v" -ge ${toString cfg.keyBelow} ]; then
      echo "warning: the node key (prefix $v) is outside the configured range [${toString cfg.keyAtLeast}, ${toString cfg.keyBelow}); the tree root may not be a hub" >&2
    fi
    key=$(${pkgs.gnugrep}/bin/grep -m1 '^private_key' ${identity})
    if [ -n "''${YGG_EXPECTED_PUBLIC_KEY:-}" ]; then
      have=$(echo "$key" | ${pkgs.gnused}/bin/sed 's/.*"\(.*\)".*/\1/' | ${pkgs.coreutils}/bin/cut -c65-128)
      [ "$have" = "$YGG_EXPECTED_PUBLIC_KEY" ] || echo "warning: the node key in ${identity} ($have) differs from the declared key ($YGG_EXPECTED_PUBLIC_KEY)" >&2
    fi
    { echo "$key"; cat ${declared}; } > ${runDir}/node.toml
    priv=$(echo "$key" | ${pkgs.gnused}/bin/sed 's/.*"\(.*\)".*/\1/')
    umask 022
    {
      echo "public_key = ''${priv:64}"
      echo "address = $(${cfg.package}/bin/yggdrasil -c ${runDir}/node.toml -a | ${pkgs.gawk}/bin/awk '{print $NF}')"
    } > ${cfg.stateDir}/public
  '';

  # --- failover (cygg) ---
  fo = cfg.failover;
  cyggConfig = toml.generate "cygg.toml" {
    interval_secs = fo.intervalSecs;
    failures = fo.failures;
    hold_secs = fo.holdSecs;
    startup_grace_secs = fo.startupGraceSecs;
    return_to_preferred = fo.returnToPreferred;
    state_file = "/var/lib/cygg/state.json";
    site = lib.mapAttrsToList (
      name: site:
      {
        inherit name;
        inherit (site) subnets;
        gateway = map (g: lib.filterAttrs (_: v: v != null) { inherit (g) name key probe; }) site.gateways;
      }
      // lib.optionalAttrs (site.pathProbe != null) { path_probe = site.pathProbe; }
    ) fo.sites;
  };
  # run by the daemon unit after `prepare`, so the daemon never starts with a configuration the agent has not written
  cyggRender = "${fo.package}/bin/cygg render ${cyggConfig} ${runDir}/node.toml";

  routeMtuCmds = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (
      addr: mtu:
      "${pkgs.iproute2}/bin/ip -6 route replace ${addr}/128 dev ${cfg.interface} mtu ${toString mtu} advmss ${toString (mtu - 60)}"
    ) cfg.routeMtu
  );

  # TCP listen ports of the peer listeners (tcp:// and tls:// and ws://), opened on the host firewall
  listenPorts = lib.unique (
    lib.concatMap (
      uri:
      let
        m = builtins.match "(tcp|tls|ws|wss)://.*:([0-9]+)(/.*)?" uri;
      in
      lib.optional (m != null) (lib.toInt (builtins.elemAt m 1))
    ) cfg.listen
  );

  # UDP listen ports of QUIC peer listeners (quic://), opened on the host firewall
  listenUdpPorts = lib.unique (
    lib.concatMap (
      uri:
      let
        m = builtins.match "quic://.*:([0-9]+)(/.*)?" uri;
      in
      lib.optional (m != null) (lib.toInt (builtins.elemAt m 0))
    ) cfg.listen
  );

  accessType = lib.types.submodule {
    options = {
      from = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        description = "Source addresses (mesh addresses of the peers, 200::/7) allowed to connect.";
      };
      protocol = lib.mkOption {
        type = lib.types.enum [
          "tcp"
          "udp"
        ];
        default = "tcp";
      };
      ports = lib.mkOption {
        type = lib.types.listOf lib.types.port;
      };
      comment = lib.mkOption {
        type = lib.types.str;
        default = "";
      };
    };
  };

  isSystemManager = tl.backendOf options == "system-manager";
  # nixnet.firewall is only declared when nixnet's firewall module is imported (core.nix does);
  # a host on the plain NixOS firewall gets the iptables rendering instead.
  hasNixnetFirewall = options.nixnet ? firewall;
  # system-manager exposes a mock networking.firewall that accepts NixOS options and touches nothing;
  # guard against both the backend and missing option surface so the mock is never written to.
  hasNixosFirewall =
    !isSystemManager && lib.hasAttrByPath [ "networking" "firewall" "extraCommands" ] options;
  hasSockets = lib.hasAttrByPath [ "systemd" "sockets" ] options;
  hasFailoverOptions =
    lib.hasAttrByPath [ "users" "users" ] options
    && lib.hasAttrByPath [ "users" "groups" ] options
    && lib.hasAttrByPath [ "systemd" "tmpfiles" "rules" ] options
    && lib.hasAttrByPath [ "systemd" "paths" ] options;
  useNixnetFirewall = hasNixnetFirewall && (config.nixnet.firewall.enable or false);
in
{
  options.nixnet.yggdrasilNg = {
    enable = lib.mkEnableOption "a node of the closed Yggdrasil-ng mesh";

    package = lib.mkOption {
      type = lib.types.package;
      default = defaultYggPackage;
      defaultText = lib.literalExpression "pkgs.callPackage ./pkgs/yggdrasil-ng/package.nix { }";
      description = "The Yggdrasil-ng package (our patched branch).";
    };

    interface = lib.mkOption {
      type = lib.types.str;
      default = "ygg";
      description = "Name of the TUN interface of the mesh.";
    };

    mtu = lib.mkOption {
      type = lib.types.ints.between 1280 65535;
      default = 65535;
      description = "TUN MTU. Large packets are fast on fast links; use `routeMtu` for slow peers.";
    };

    listen = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "tcp://203.0.113.5:5351" ];
      description = "Peer listener URIs. TCP (`tcp://`, `tls://`, `ws://`, `wss://`) and UDP (`quic://`) listener ports are opened on the host firewall.";
    };

    peers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "tcp://203.0.113.5:5351" ];
      description = "Peers to dial (static; there is no multicast discovery).";
    };

    allowedPublicKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Public keys (hex) that may peer with this node: the closed mesh. Empty means the node accepts and dials nobody it is not configured for, so set it.";
    };

    groupPassword = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional shared password gating sessions (a second wall besides the keys). A plain value ends in the store: leave null unless the value is public.";
    };

    notsentLowat = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 16384;
      description = "TCP_NOTSENT_LOWAT (bytes) on the peer sockets, 0 = off (YGG_NOTSENT_LOWAT).";
    };

    tcpCongestion = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "bbr";
      description = "Congestion control of the peer sockets (YGG_TCP_CONGESTION; null = the host's default).";
    };

    cpuWeight = lib.mkOption {
      type = lib.types.ints.between 1 10000;
      default = 10000;
      description = "systemd CPUWeight of the unit.";
    };

    expectedPublicKey = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "The public key (hex) this node is declared to run (from the registry). It is part of the unit, so a change restarts the unit at the next switch, and the start-up script warns when the key in the identity file differs. Null = not declared.";
    };
    keyAtLeast = lib.mkOption {
      type = lib.types.ints.between 0 65535;
      default = 0;
      description = "Lower bound of the first 16 bits of the public key, applied when the key is generated (the node repeats until the key is in range). Non-hubs set 256 (0x0100): the tree root is the node with the lowest key and must be a hub.";
    };
    keyBelow = lib.mkOption {
      type = lib.types.ints.between 1 65536;
      default = 65536;
      description = "Upper bound (exclusive) of the first 16 bits of the public key, applied when the key is generated. Hubs set 16 (0x0010), so a hub is always the lowest key and so the tree root.";
    };

    stateDir = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/yggdrasil-ng";
      description = "Root-only state: the node identity (private key). `public` in it holds the public key and address.";
    };

    ckr = {
      enable = lib.mkEnableOption "crypto-key routing (IPv4/IPv6 networks through the mesh, node by node)";
      addresses = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "10.99.0.2/24" ];
        description = "Extra addresses (CIDR) of the TUN: the source address of this node's CKR traffic.";
      };
      remoteSubnets = lib.mkOption {
        type = lib.types.attrsOf (lib.types.listOf lib.types.str);
        default = { };
        example = {
          "<peer public key hex>" = [ "192.0.2.0/24" ];
        };
        description = "Networks reachable through a peer (its public key in hex). A peer's own TUN address must be listed for it too.";
      };
      installSystemRoutes = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Let the node install the routes of the remote subnets in the system routing table.";
      };
      gateway = {
        enable = lib.mkEnableOption "iptables forwarding and NAT data plane for CKR gateway clients";
        exitExcluded = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [
            "10.0.0.0/8"
            "192.168.0.0/16"
          ];
          description = "IPv4 CIDRs that exit-mode clients must never reach (private, special, or internal planes).";
        };
        clients = lib.mkOption {
          type = lib.types.listOf (
            lib.types.submodule {
              options = {
                name = lib.mkOption {
                  type = lib.types.str;
                  description = "Short label for rule comments.";
                };
                address = lib.mkOption {
                  type = lib.types.str;
                  description = "Client IPv4 address on the mesh interface (without prefix length).";
                };
                ranges = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  default = [ ];
                  description = "Destination IPv4 CIDRs this client may forward to.";
                };
                masqueradeRanges = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  default = [ ];
                  description = "Subset of `ranges` masqueraded when leaving an interface other than the mesh interface.";
                };
                exitAddress = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "Optional dedicated exit-namespace IPv4 address (without prefix length) forwarded to the Internet outside `exitExcluded` and masqueraded on egress.";
                };
              };
            }
          );
          default = [ ];
          description = "CKR clients served by this gateway.";
        };
      };
    };

    failover = {
      enable = lib.mkEnableOption "automatic gateway failover for routed networks (cygg): an agent probes the gateways of each site, and the daemon's remote subnets follow the chosen one (a restart of the daemon, which has no reload)";
      package = lib.mkOption {
        type = lib.types.package;
        default = defaultCyggPackage;
        defaultText = lib.literalExpression "pkgs.callPackage ./pkgs/cygg/package.nix { }";
        description = "The cygg package.";
      };
      sites = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule {
            options = {
              subnets = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                example = [ "192.0.2.0/24" ];
                description = "The ranges of this site (the `inetv4` keyword too). A range may belong to one site only, and must not be in ckr.remoteSubnets.";
              };
              pathProbe = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = "An IPv4 address inside the site that the current gateway answers: checks the routed path, not only the gateway node. Null = not checked.";
              };
              gateways = lib.mkOption {
                type = lib.types.listOf (
                  lib.types.submodule {
                    options = {
                      name = lib.mkOption { type = lib.types.str; };
                      key = lib.mkOption {
                        type = lib.types.str;
                        description = "Public key of the gateway node (hex).";
                      };
                      probe = lib.mkOption {
                        type = lib.types.nullOr lib.types.str;
                        default = null;
                        description = "Mesh address to probe; null = derived from the key.";
                      };
                    };
                  }
                );
                description = "In order of preference; the first one is used at the start.";
              };
            };
          }
        );
        default = { };
      };
      intervalSecs = lib.mkOption {
        type = lib.types.ints.positive;
        default = 2;
        description = "Seconds between probe rounds.";
      };
      failures = lib.mkOption {
        type = lib.types.ints.positive;
        default = 3;
        description = "Missed rounds of the current gateway before another one is chosen.";
      };
      holdSecs = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 30;
        description = "Minimum seconds between two switches (each one restarts the daemon and cuts connections).";
      };
      startupGraceSecs = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 10;
        description = "Seconds after the agent starts in which nothing is judged.";
      };
      returnToPreferred = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Go back to the first gateway of a site when it answers again. Default: stay.";
      };
    };

    routeMtu = lib.mkOption {
      type = lib.types.attrsOf (lib.types.ints.between 1280 65535);
      default = { };
      example = {
        "200:1111:2222::1" = 1400;
      };
      description = "Per-peer route MTU (peer address to MTU), for peers behind a slow link; the TCP MSS follows (MTU - 60).";
    };

    ingestForward = {
      enable = lib.mkEnableOption "a host-side forwarder: a systemd-socket-proxyd that listens on the node address only and forwards plain TCP into the mesh (one forwarder per host, so pods need neither a mesh identity nor the host network)";
      address = lib.mkOption {
        type = lib.types.str;
        default = "";
        example = "192.0.2.11";
        description = "The only address the forwarder binds (the k3s node IP). It never listens on a wildcard or on the mesh interface.";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 4318;
        description = "TCP port, the same on the listening side and at the target.";
      };
      target = lib.mkOption {
        type = lib.types.str;
        default = "";
        example = "2001:db8:aaaa:bbbb:cccc:dddd:eeee:ffff";
        description = "Mesh address (IPv6, without brackets) the connections are forwarded to.";
      };
      allowFrom = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "10.11.42.0/24" ];
        description = "IPv4 source ranges (the pod pools) the host firewall admits to the forwarder; everything else is dropped.";
      };
      fallback = {
        port = lib.mkOption {
          type = lib.types.nullOr lib.types.port;
          default = null;
          example = 4319;
          description = "A second forwarder on the same node address and for the same sources, to a second mesh target (the fallback receiver when the first target fails): its listen port. null = none.";
        };
        target = lib.mkOption {
          type = lib.types.str;
          default = "";
          example = "2001:db8:1111:2222:3333:4444:5555:6666";
          description = "Mesh address (IPv6, without brackets) of the fallback receiver.";
        };
        targetPort = lib.mkOption {
          type = lib.types.port;
          default = 4318;
          description = "TCP port of the fallback receiver.";
        };
      };
    };

    rendered = lib.mkOption {
      internal = true;
      readOnly = true;
      description = "The values the unit is rendered from, as plain data (the checks read these: reading the generated files would need a build at evaluation time).";
    };

    access = lib.mkOption {
      type = lib.types.listOf accessType;
      default = [ ];
      description = "Inbound allows on the mesh interface. Everything else inbound is dropped.";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        nixnet.yggdrasilNg.rendered = {
          declared = declaredAttrs;
          inherit routeMtuCmds listenPorts listenUdpPorts;
          ckrGateway = {
            enable = cfg.ckr.gateway.enable;
            clientCount = lib.length cfg.ckr.gateway.clients;
          };
          keyRange = {
            atLeast = cfg.keyAtLeast;
            below = cfg.keyBelow;
          };
          expectedPublicKey = cfg.expectedPublicKey;
          ingestForward = lib.optionalAttrs ingest.enable {
            inherit (ingest)
              address
              port
              target
              allowFrom
              ;
            listen = "${ingest.address}:${toString ingest.port}";
            forwardTo = "${ingest.target}:${toString ingest.port}"; # systemd-socket-proxyd splits at the last colon and cannot take brackets
            fallback = lib.optionalAttrs (fb != null) {
              listen = "${ingest.address}:${toString fb.port}";
              forwardTo = "${fb.target}:${toString fb.targetPort}";
            };
          };
        };

        assertions = [
          {
            assertion = cfg.allowedPublicKeys != [ ] || (cfg.peers == [ ] && cfg.listen == [ ]);
            message = "nixnet.yggdrasilNg: peers or listeners are set but allowedPublicKeys is empty; the mesh must be closed (list the keys).";
          }
        ];

        systemd.services.yggdrasil-ng = {
          description = "Yggdrasil-ng mesh node";
          wantedBy = [ "multi-user.target" ];
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          environment =
            lib.optionalAttrs (cfg.notsentLowat > 0) { YGG_NOTSENT_LOWAT = toString cfg.notsentLowat; }
            // lib.optionalAttrs (cfg.tcpCongestion != null) { YGG_TCP_CONGESTION = cfg.tcpCongestion; }
            # the key this node is declared to run: part of the unit, so a change of the declared key restarts the unit when the
            # configuration is switched (the key itself is in the identity file, which no generated option contains)
            // lib.optionalAttrs (cfg.expectedPublicKey != null) {
              YGG_EXPECTED_PUBLIC_KEY = cfg.expectedPublicKey;
            };
          serviceConfig = {
            ExecStartPre =
              if fo.enable then
                [
                  "${prepare}"
                  cyggRender
                ]
              else
                "${prepare}";
            ExecStart = "${cfg.package}/bin/yggdrasil -c ${runDir}/node.toml -l warn";
            ExecStartPost = lib.mkIf (cfg.routeMtu != { }) (
              pkgs.writeShellScript "yggdrasil-ng-routes" ''
                for i in $(seq 20); do ${pkgs.iproute2}/bin/ip link show ${cfg.interface} >/dev/null 2>&1 && break; sleep 0.5; done
                ${routeMtuCmds}
              ''
            );
            RuntimeDirectory = "yggdrasil-ng";
            RuntimeDirectoryMode = "0700";
            StateDirectory = "yggdrasil-ng";
            StateDirectoryMode = "0700";
            Restart = "always";
            RestartSec = 2;
            CPUWeight = cfg.cpuWeight;
            AmbientCapabilities = [ "CAP_NET_ADMIN" ];
            CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];
            DeviceAllow = [ "/dev/net/tun rw" ];
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
              "AF_NETLINK"
              "AF_UNIX"
            ];
          };
        };
      }

      # peer listeners on the host firewall + the inbound policy of the mesh interface
      (lib.mkIf useNixnetFirewall (
        lib.optionalAttrs hasNixnetFirewall {
          nixnet.firewall.allow =
            (map (p: {
              protocol = "tcp";
              ports = [ p ];
              comment = "yggdrasil-ng peer listener";
            }) listenPorts)
            ++ (map (p: {
              protocol = "udp";
              ports = [ p ];
              comment = "yggdrasil-ng peer listener (quic)";
            }) listenUdpPorts)
            ++ (map (a: {
              inherit (a) protocol ports;
              sourcesV6 = a.from;
              interface = cfg.interface;
              comment = if a.comment != "" then a.comment else "yggdrasil-ng access";
            }) cfg.access);
        }
      ))

      (lib.optionalAttrs hasNixosFirewall (
        lib.mkIf (!useNixnetFirewall) {
          networking.firewall.allowedTCPPorts = listenPorts;
          networking.firewall.allowedUDPPorts = listenUdpPorts;
          networking.firewall.extraCommands = lib.concatMapStringsSep "\n" (
            a:
            lib.concatMapStringsSep "\n" (
              src:
              lib.concatMapStringsSep "\n" (
                port:
                "ip6tables -A nixos-fw -i ${cfg.interface} -s ${src}/128 -p ${a.protocol} --dport ${toString port} -j nixos-fw-accept"
              ) a.ports
            ) a.from
          ) cfg.access;
          networking.firewall.extraStopCommands = lib.concatMapStringsSep "\n" (
            a:
            lib.concatMapStringsSep "\n" (
              src:
              lib.concatMapStringsSep "\n" (
                port:
                "ip6tables -D nixos-fw -i ${cfg.interface} -s ${src}/128 -p ${a.protocol} --dport ${toString port} -j nixos-fw-accept || true"
              ) a.ports
            ) a.from
          ) cfg.access;
        }
      ))

      # CKR gateway iptables data plane (NixOS iptables firewall only; hosts manage net.ipv4.ip_forward themselves)
      (lib.mkIf cfg.ckr.gateway.enable {
        assertions = [
          {
            assertion = cfg.ckr.enable;
            message = "nixnet.yggdrasilNg.ckr.gateway: requires nixnet.yggdrasilNg.ckr.enable = true.";
          }
          {
            assertion = hasNixosFirewall && !useNixnetFirewall;
            message = "nixnet.yggdrasilNg.ckr.gateway renders iptables chains for the NixOS firewall; system-manager and nixnet.firewall are not supported.";
          }
          {
            assertion = lib.all (
              c: lib.all (r: lib.elem r c.ranges) c.masqueradeRanges
            ) cfg.ckr.gateway.clients;
            message = "nixnet.yggdrasilNg.ckr.gateway: every entry in masqueradeRanges must be a member of ranges.";
          }
        ];
      })

      (lib.optionalAttrs hasNixosFirewall (
        lib.mkIf (cfg.ckr.gateway.enable && !useNixnetFirewall && cfg.ckr.gateway.clients != [ ]) (
          let
            ifc = cfg.interface;
            clients = cfg.ckr.gateway.clients;
            exits = lib.filter (c: c.exitAddress != null) clients;
            inputRules = c: [
              "iptables -A nixos-fw -i ${ifc} -s ${c.address}/32 -j nixos-fw-accept -m comment --comment 'ygg ckr client ${c.name}'"
            ];
            inputStopRules = c: [
              "iptables -D nixos-fw -i ${ifc} -s ${c.address}/32 -j nixos-fw-accept -m comment --comment 'ygg ckr client ${c.name}' 2>/dev/null || true"
            ];
            fwdRules =
              c:
              (map (
                r:
                "iptables -A nixos-fw-ygg-fwd -i ${ifc} -s ${c.address}/32 -d ${r} -j ACCEPT -m comment --comment 'ygg ckr client ${c.name}'"
              ) c.ranges)
              ++ [
                "iptables -A nixos-fw-ygg-fwd -o ${ifc} -d ${c.address}/32 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT -m comment --comment 'ygg ckr client ${c.name}'"
              ];
            exitFwdRules =
              c:
              (map (
                d:
                "iptables -A nixos-fw-ygg-fwd -i ${ifc} -s ${c.exitAddress}/32 -d ${d} -j DROP -m comment --comment 'ygg ckr exit ${c.name}: not into ${d}'"
              ) cfg.ckr.gateway.exitExcluded)
              ++ [
                "iptables -A nixos-fw-ygg-fwd -i ${ifc} -o ${ifc} -s ${c.exitAddress}/32 -j DROP -m comment --comment 'ygg ckr exit ${c.name}: not back into the mesh'"
                "iptables -A nixos-fw-ygg-fwd -i ${ifc} -s ${c.exitAddress}/32 -j ACCEPT -m comment --comment 'ygg ckr exit ${c.name}'"
                "iptables -A nixos-fw-ygg-fwd -o ${ifc} -d ${c.exitAddress}/32 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT -m comment --comment 'ygg ckr exit ${c.name}'"
                "iptables -A nixos-fw-ygg-fwd -o ${ifc} -d ${c.exitAddress}/32 -j DROP -m comment --comment 'ygg ckr exit ${c.name}: nothing opens a connection towards the namespace'"
              ];
            natRules =
              c:
              map (
                r:
                "iptables -t nat -A nixos-fw-ygg-masq -s ${c.address}/32 -d ${r} ! -o ${ifc} -j MASQUERADE -m comment --comment 'ygg ckr client ${c.name}'"
              ) c.masqueradeRanges;
            exitNatRules = c: [
              "iptables -t nat -A nixos-fw-ygg-masq -s ${c.exitAddress}/32 ! -o ${ifc} -j MASQUERADE -m comment --comment 'ygg ckr exit ${c.name}'"
            ];
          in
          {
            networking.firewall = {
              extraCommands = lib.concatStringsSep "\n" (
                (lib.concatMap inputRules clients)
                ++ [
                  "iptables -N nixos-fw-ygg-fwd 2>/dev/null || true"
                  "iptables -F nixos-fw-ygg-fwd"
                  "iptables -t nat -N nixos-fw-ygg-masq 2>/dev/null || true"
                  "iptables -t nat -F nixos-fw-ygg-masq"
                ]
                ++ (lib.concatMap fwdRules clients)
                ++ (lib.concatMap exitFwdRules exits)
                ++ [
                  "iptables -A nixos-fw-ygg-fwd -i ${ifc} -j DROP -m comment --comment 'ygg: nothing else from the mesh is forwarded'"
                ]
                ++ (lib.concatMap natRules clients)
                ++ (lib.concatMap exitNatRules exits)
                ++ [
                  "iptables -D FORWARD -j nixos-fw-ygg-fwd 2>/dev/null || true"
                  "iptables -I FORWARD 1 -j nixos-fw-ygg-fwd"
                  "iptables -t nat -D POSTROUTING -j nixos-fw-ygg-masq 2>/dev/null || true"
                  "iptables -t nat -I POSTROUTING 1 -j nixos-fw-ygg-masq"
                ]
              );
              extraStopCommands = lib.concatStringsSep "\n" (
                (lib.concatMap inputStopRules clients)
                ++ [
                  "iptables -D FORWARD -j nixos-fw-ygg-fwd 2>/dev/null || true"
                  "iptables -F nixos-fw-ygg-fwd 2>/dev/null || true"
                  "iptables -X nixos-fw-ygg-fwd 2>/dev/null || true"
                  "iptables -t nat -D POSTROUTING -j nixos-fw-ygg-masq 2>/dev/null || true"
                  "iptables -t nat -F nixos-fw-ygg-masq 2>/dev/null || true"
                  "iptables -t nat -X nixos-fw-ygg-masq 2>/dev/null || true"
                ]
              );
            };
          }
        )
      ))

      # automatic gateway failover: the agent (own user, CAP_NET_RAW only) probes and writes its state file; a path unit restarts the
      # daemon when that file changes, and the daemon's own ExecStartPre renders the chosen gateways into its configuration
      (lib.mkIf (fo.enable && !hasFailoverOptions) {
        assertions = [
          {
            assertion = false;
            message = "nixnet.yggdrasilNg.failover needs users, systemd.tmpfiles.rules and systemd.paths, which this module system does not declare.";
          }
        ];
      })

      (lib.optionalAttrs hasFailoverOptions (
        lib.mkIf fo.enable {
          assertions = [
            {
              assertion = cfg.ckr.enable && fo.sites != { };
              message = "nixnet.yggdrasilNg.failover: needs ckr.enable and at least one site.";
            }
          ];
          users.users.cygg = {
            isSystemUser = true;
            group = "cygg";
            description = "cygg gateway failover agent";
          };
          users.groups.cygg = { };
          systemd.tmpfiles.rules = [ "d /var/lib/cygg 0755 cygg cygg -" ];
          systemd.services.cygg = {
            description = "Gateway failover agent for the Yggdrasil-ng mesh";
            wantedBy = [ "multi-user.target" ];
            after = [ "yggdrasil-ng.service" ];
            wants = [ "yggdrasil-ng.service" ];
            serviceConfig = {
              ExecStart = "${fo.package}/bin/cygg run ${cyggConfig}";
              User = "cygg";
              Group = "cygg";
              StateDirectory = "cygg";
              StateDirectoryMode = "0755";
              Restart = "always";
              RestartSec = 2;
              AmbientCapabilities = [ "CAP_NET_RAW" ];
              CapabilityBoundingSet = [ "CAP_NET_RAW" ];
              NoNewPrivileges = true;
              ProtectSystem = "strict";
              ProtectHome = true;
              PrivateTmp = true;
              PrivateDevices = true;
              ProtectKernelTunables = true;
              ProtectKernelModules = true;
              ProtectControlGroups = true;
              LockPersonality = true;
              MemoryDenyWriteExecute = true;
              RestrictNamespaces = true;
              RestrictRealtime = true;
              RestrictAddressFamilies = [
                "AF_INET"
                "AF_INET6"
              ];
              SystemCallFilter = [ "@system-service" ];
            };
          };
          systemd.paths.cygg-apply = {
            wantedBy = [ "multi-user.target" ];
            pathConfig.PathChanged = "/var/lib/cygg/state.json";
          };
          systemd.services.cygg-apply = {
            description = "Restart the Yggdrasil-ng daemon with the gateways the agent chose";
            serviceConfig = {
              Type = "oneshot";
              ExecStart = "${pkgs.systemd}/bin/systemctl restart yggdrasil-ng.service";
            };
          };
        }
      ))

      # the ingest forwarder: socket-activated, bound to the node address only
      (lib.mkIf (ingest.enable && !hasSockets) {
        assertions = [
          {
            assertion = false;
            message = "nixnet.yggdrasilNg.ingestForward needs systemd.sockets, which this module system does not declare (system-manager hosts do not run the forwarder).";
          }
        ];
      })

      (lib.optionalAttrs hasSockets (
        lib.mkIf ingest.enable {
          assertions = [
            {
              assertion = ingest.address != "" && ingest.target != "" && ingest.allowFrom != [ ];
              message = "nixnet.yggdrasilNg.ingestForward: address, target and allowFrom must all be set.";
            }
            {
              assertion =
                !(lib.elem ingest.address [
                  "0.0.0.0"
                  "::"
                  ""
                ]);
              message = "nixnet.yggdrasilNg.ingestForward.address must be one concrete address, never a wildcard.";
            }
            {
              assertion = fb == null || (fb.target != "" && fb.port != ingest.port);
              message = "nixnet.yggdrasilNg.ingestForward.fallback: a target, and a port other than ingestForward.port.";
            }
          ];
          systemd.sockets.yggdrasil-ingest-fallback = lib.mkIf (fb != null) {
            description = "Ingest forwarder into the mesh, fallback receiver (${ingest.address}:${toString fb.port})";
            wantedBy = [ "sockets.target" ];
            listenStreams = [ "${ingest.address}:${toString fb.port}" ];
            socketConfig = {
              FreeBind = true;
              Accept = false;
            };
          };
          systemd.services.yggdrasil-ingest-fallback = lib.mkIf (fb != null) {
            description = "Ingest forwarder into the mesh, fallback receiver";
            after = [ "yggdrasil-ng.service" ];
            serviceConfig = {
              ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd ${fb.target}:${toString fb.targetPort}";
              DynamicUser = true;
              PrivateTmp = true;
              PrivateDevices = true;
              ProtectSystem = "strict";
              ProtectHome = true;
              NoNewPrivileges = true;
              RestrictAddressFamilies = [
                "AF_INET"
                "AF_INET6"
                "AF_UNIX"
              ];
            };
          };
          systemd.sockets.yggdrasil-ingest = {
            description = "Ingest forwarder into the mesh (${ingest.address}:${toString ingest.port})";
            wantedBy = [ "sockets.target" ];
            listenStreams = [ "${ingest.address}:${toString ingest.port}" ];
            socketConfig = {
              FreeBind = true; # the node address may come up after the socket
              Accept = false;
            };
          };
          systemd.services.yggdrasil-ingest = {
            description = "Ingest forwarder into the mesh";
            after = [ "yggdrasil-ng.service" ];
            serviceConfig = {
              ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd ${ingest.target}:${toString ingest.port}";
              DynamicUser = true;
              PrivateTmp = true;
              PrivateDevices = true;
              ProtectSystem = "strict";
              ProtectHome = true;
              NoNewPrivileges = true;
              RestrictAddressFamilies = [
                "AF_INET"
                "AF_INET6"
                "AF_UNIX"
              ];
            };
          };
        }
      ))

      (lib.mkIf (ingest.enable && useNixnetFirewall) (
        lib.optionalAttrs hasNixnetFirewall {
          nixnet.firewall.allow = [
            {
              protocol = "tcp";
              ports = [ ingest.port ] ++ fbPorts;
              sourcesV4 = ingest.allowFrom;
              comment = "ingest forwarder: pod pools only";
            }
          ];
        }
      ))

      (lib.optionalAttrs hasNixosFirewall (
        lib.mkIf (ingest.enable && !useNixnetFirewall) {
          networking.firewall.extraCommands = lib.concatMapStringsSep "\n" (
            src:
            lib.concatMapStringsSep "\n" (
              port:
              "iptables -A nixos-fw -s ${src} -d ${ingest.address} -p tcp --dport ${toString port} -j nixos-fw-accept -m comment --comment yggdrasil-ingest"
            ) ([ ingest.port ] ++ fbPorts)
          ) ingest.allowFrom;
          networking.firewall.extraStopCommands = lib.concatMapStringsSep "\n" (
            src:
            lib.concatMapStringsSep "\n" (
              port:
              "iptables -D nixos-fw -s ${src} -d ${ingest.address} -p tcp --dport ${toString port} -j nixos-fw-accept -m comment --comment yggdrasil-ingest || true"
            ) ([ ingest.port ] ++ fbPorts)
          ) ingest.allowFrom;
        }
      ))
    ]
  );
}
