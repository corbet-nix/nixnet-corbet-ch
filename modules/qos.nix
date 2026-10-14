# SPDX-License-Identifier: MIT OR Apache-2.0
# nixnet.qos -- declarative traffic classes, so one shared uplink never lets bulk traffic stall
# latency-critical traffic.
#
# NixOS-only, and honest about it: it needs systemd units, tc, nftables and a kernel with the
# scheduler modules, none of which system-manager can promise (R1: a NixOS-only module may name
# nixpkgs attributes). It couples to nothing else in this repo and imports no other module; the
# only sibling it looks at is `nixnet.firewall.table`, and only to refuse a colliding name.
#
# WHAT IT DOES
#   * ranks a handful of declared CLASSES (etcd/k3s control, database replication, DRBD, apps,
#     bulk) and labels every packet leaving the uplink with one of them (nftables, own table, never
#     a ruleset flush; cgroup slices are the declarative handle for "this service is bulk");
#   * shapes the uplink to a little below its MEASURED rate with HTB + fq_codel leaves, or CAKE, so
#     the queue forms HERE, where classes are honoured, and not in the provider's FIFO or policer;
#   * treats tunnel devices according to what the tunnel keeps. VXLAN and IPsec keep
#     skb->priority, so the inner packet only needs a LABEL (`tunnels.<dev> = { }`); WireGuard
#     clears the priority, the mark and the DSCP (measured, QOS-4), so its device is SHAPED on the
#     inner packet (`tunnels.<dev>.rate`). A datapath that re-injects the VXLAN packet through an
#     ingress redirect (Cilium IPsec) also clears the label (QOS-7); `tunnels.<dev>.vxlanPort`
#     makes the uplink read the inner header instead. docs/qos.md has the table.
#
# WHAT IT DELIBERATELY DOES NOT DO
#   * guess the rate: `rate` has no default. Measure the real sustainable rate (iperf3 between two
#     of your own nodes, both directions, several streams) and write it down.
#   * share the root qdisc with another owner. Anything else that replaces the root qdisc of a
#     shaped device (Cilium's bandwidth manager does, at every agent start) takes the device from
#     the shaper until the drift timer below puts it back and logs it; docs/qos.md says which of
#     the two to turn off.
#   * ingress shaping: the contended resource is the sender's queue; see docs/qos.md.
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:

let
  cfg = config.nixnet.qos;
  q = import ../lib/qos.nix { inherit lib; };

  portSpec = lib.types.either lib.types.port (lib.types.strMatching "[0-9]+-[0-9]+");
  devName = lib.types.strMatching "[A-Za-z0-9_=+.-]{1,15}";

  matchType = lib.types.submodule {
    options = {
      protocol = lib.mkOption {
        type = lib.types.nullOr (
          lib.types.enum [
            "tcp"
            "udp"
            "sctp"
          ]
        );
        default = null;
        description = "Layer-4 protocol. Required when any port is given; alone, matches the whole protocol.";
      };
      ports = lib.mkOption {
        type = lib.types.listOf portSpec;
        default = [ ];
        example = [
          2379
          2380
          "7788-7999"
        ];
        description = ''
          Ports of the SERVICE, matched as source OR destination, so a server's replies and its
          clients' requests land in the same class. A range is written "7788-7999".
        '';
      };
      dport = lib.mkOption {
        type = lib.types.listOf portSpec;
        default = [ ];
        description = "Destination ports only. Exclusive with `ports`.";
      };
      sport = lib.mkOption {
        type = lib.types.listOf portSpec;
        default = [ ];
        description = "Source ports only. Exclusive with `ports`.";
      };
      src = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "10.0.0.0/8" ];
        description = "Source prefixes (IPv4 and IPv6 may be mixed; each family forms its own rule).";
      };
      dst = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Destination prefixes.";
      };
      cgroup = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "system.slice/zfs-send.service";
        description = ''
          cgroup v2 path of the sending service, relative to the cgroup root. netfilter-only: the
          path must exist when the table loads, and a recreated cgroup has a new identity, so
          prefer `slices` (below) for anything that is not a single long-lived unit.
        '';
      };
      mark = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.u32;
        default = null;
        description = "Packet mark to match (netfilter-only). Mind other users of the mark, Cilium among them.";
      };
      markMask = lib.mkOption {
        type = lib.types.ints.u32;
        default = 4294967295;
        description = "Bits of the mark that are compared.";
      };
    };
  };

  classType = lib.types.submodule {
    options = {
      description = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "What this class is for. Rendered nowhere; worth writing for the next reader.";
      };
      priority = lib.mkOption {
        type = lib.types.ints.between 1 8;
        description = "Service order: 1 is served first. Unique across classes.";
      };
      share = lib.mkOption {
        type = lib.types.ints.between 1 100;
        default = 5;
        description = ''
          Guaranteed percentage of the shaped rate (HTB `rate`; every class may borrow up to the
          whole rate). The guarantees are what keeps the lowest class from being starved outright.
          Ignored by CAKE, whose tin thresholds are fixed.
        '';
      };
      dscp = lib.mkOption {
        type = lib.types.either (lib.types.ints.between 0 63) (lib.types.enum (lib.attrNames q.dscpNames));
        default = "cs0";
        description = "Code point stamped on this class's packets on the uplink (see `dscp.stamp`).";
      };
      match = lib.mkOption {
        type = lib.types.listOf matchType;
        default = [ ];
        description = "Rules selecting this class; first matching class in priority order wins.";
      };
    };
  };

  tunnelType = lib.types.submodule {
    options.rate = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = ''
        null: LABEL the device. Header-only rules set `skb->priority` on the inner packet and nothing
        else, so a tunnel that preserves the priority (VXLAN, IPsec) carries the class to the uplink,
        which then queues the encapsulated packet by its inner class. No queue is added.

        A number: SHAPE the device at this many Mbit/s, used as written, with the same classes on
        the inner packet. Needed for WireGuard, which clears the priority, the mark and the DSCP
        (QOS-4), so the uplink can never see the inner class. Size it below the uplink's shaped rate
        minus the encapsulation overhead (about 4% for WireGuard), so the inner queue, where the
        classes are honoured, is the one that fills.
      '';
    };

    options.vxlanPort = lib.mkOption {
      type = lib.types.nullOr lib.types.port;
      default = null;
      example = 8472;
      description = ''
        Label tunnels only: the UDP destination port of this VXLAN device's outer packets (Cilium:
        8472). Set, the `forward` hook of the uplink classifies those packets by the header fields
        of the IPv4 packet INSIDE them (protocol and ports of the header rules; see docs/qos.md
        for what it does not read), as well as keeping the label.

        Needed when a datapath hands the outer packet back to the stack through an ingress
        redirect, which is how Cilium's IPsec mode passes VXLAN packets to XFRM: the kernel sets
        `skb->priority` to 0 in that redirect, so the label is gone before the packet reaches the
        uplink and the packet would be queued in the default class. Harmless where it never
        happens: a packet that still carries a class is left alone.
      '';
    };
  };

  # ── Derived ─────────────────────────────────────────────────────────────────────────────────
  ranked = q.rankClasses cfg.classes;
  defaultClass = lib.findFirst (c: c.name == cfg.defaultClass) null ranked;
  haveClasses = ranked != [ ] && defaultClass != null;

  uplinkKbit = cfg.rate * 1000 * cfg.shaperPercent / 100;
  memoryBytes = cfg.memoryLimit * 1048576;

  gsoFor =
    kbit:
    if cfg.engine == "cake" then
      null
    else if cfg.gsoMaxSize == null then
      q.autoGsoMax kbit
    else if cfg.gsoMaxSize >= 65536 then
      null
    else
      cfg.gsoMaxSize;

  tcFor =
    dev: kbit: classify: mode:
    q.mkTc {
      inherit
        dev
        classify
        mode
        memoryBytes
        defaultClass
        ;
      inherit (cfg) engine;
      rateKbit = kbit;
      classes = ranked;
      rttMs = cfg.rttMs;
      leafArgs = cfg.leafArgs;
      cakeArgs = cfg.cakeArgs;
      gsoMax = gsoFor kbit;
    };

  devices =
    if !haveClasses then
      { }
    else
      {
        ${cfg.uplink} = tcFor cfg.uplink uplinkKbit false "shape" // {
          kind = "shape";
        };
      }
      // lib.mapAttrs (
        dev: t:
        if t.rate == null then
          tcFor dev 0 true "label" // { kind = "label"; }
        else
          tcFor dev (t.rate * 1000) true "shape" // { kind = "shape"; }
      ) cfg.tunnels;

  vxlanPorts = lib.unique (
    lib.filter (p: p != null) (lib.mapAttrsToList (_: t: t.vxlanPort) cfg.tunnels)
  );

  nftText = q.mkNft {
    inherit (cfg) table engine;
    inherit defaultClass vxlanPorts;
    uplink = cfg.uplink;
    classes = ranked;
    slices = cfg.slices.enable;
    stamp = cfg.dscp.stamp;
    trustIncoming = cfg.dscp.trustIncoming;
  };
  nftFile = pkgs.writeText "nixnet-qos.nft" nftText;

  scriptText = lines: lib.concatStringsSep "\n" lines;

  deviceUnitOf = dev: "${utils.escapeSystemdPath "/sys/subsystem/net/devices/${dev}"}.device";

  applyScript =
    d:
    pkgs.writeShellApplication {
      name = "nixnet-qos-apply";
      runtimeInputs = [
        pkgs.iproute2
        pkgs.coreutils
        pkgs.gnused
      ];
      text = scriptText d.apply;
    };
  clearScript =
    d:
    pkgs.writeShellApplication {
      name = "nixnet-qos-clear";
      runtimeInputs = [
        pkgs.iproute2
        pkgs.coreutils
      ];
      text = scriptText d.clear;
    };

  sliceUnits = map (c: "nixnet-qos-${c.name}.slice") ranked;

  # Everything the drift timer checks, in one place so the unit and the test read the same text.
  reconcile = pkgs.writeShellApplication {
    name = "nixnet-qos-reconcile";
    runtimeInputs = [
      pkgs.iproute2
      pkgs.nftables
      pkgs.systemd
      pkgs.gnugrep
      pkgs.util-linux
      pkgs.coreutils
    ];
    text = ''
      active() { systemctl is-active --quiet "$1"; }

      if active nixnet-qos-classify.service && ! nft list table inet ${cfg.table} >/dev/null 2>&1; then
        logger -t nixnet-qos "table inet ${cfg.table} is gone; re-applying the classification"
        systemctl restart nixnet-qos-classify.service
      fi

      ${lib.concatMapStringsSep "\n" (dev: ''
        if ip link show dev ${dev} >/dev/null 2>&1; then
          # A switch can add the device's wants while that device already exists.
          # No new device event then starts the service; convergence must do it.
          if ! active nixnet-qos-${dev}.service; then
            logger -t nixnet-qos "${dev} exists without its declared QoS service; starting it"
            systemctl start nixnet-qos-${dev}.service
          fi
          ${
            if devices.${dev}.kind == "label" then
              ''
                seen=$(tc qdisc show dev ${dev} root)
                if [[ "$seen" != "qdisc prio 1: "* ]]; then
                  logger -t nixnet-qos "the class labels on ${dev} are gone (something replaced its root qdisc); re-applying"
                  systemctl restart nixnet-qos-${dev}.service
                fi
              ''
            else
              ''
                root=$(tc qdisc show dev ${dev} root)
                if [[ "$root" != "qdisc ${cfg.engine} 1: "* ]]; then
                  logger -t nixnet-qos "root qdisc of ${dev} is no longer ours (something replaced it); re-applying"
                  systemctl restart nixnet-qos-${dev}.service
                fi
              ''
          }
        fi
      '') (lib.attrNames devices)}
    '';
  };

  defaultClasses = {
    control = {
      description = "etcd, the Kubernetes API and the k3s supervisor: tiny, and the cluster stops when they stall.";
      priority = 1;
      share = 10;
      dscp = "cs6";
      match = [
        {
          protocol = "tcp";
          ports = [
            2379
            2380
            6443
            9345
          ];
        }
      ];
    };
    database = {
      description = "Postgres on the node network (client and replication).";
      priority = 2;
      share = 30;
      dscp = "af21";
      match = [
        {
          protocol = "tcp";
          ports = [ 5432 ];
        }
      ];
    };
    drbd = {
      description = "DRBD replication. One TCP connection carries both live writes and resync, so a resync is throttled in DRBD (c-max-rate), not here.";
      priority = 3;
      share = 25;
      dscp = "af22";
      match = [
        {
          protocol = "tcp";
          ports = [ "7788-7999" ];
        }
      ];
    };
    app = {
      description = "Everything not claimed by a rule: application and tunnel traffic.";
      priority = 4;
      share = 25;
      dscp = "cs0";
    };
    bulk = {
      description = "Backups, resyncs, object-store replication. Put such services in nixnet-qos-bulk.slice.";
      priority = 5;
      share = 10;
      dscp = "le";
    };
  };
in
{
  options.nixnet.qos = {
    enable = lib.mkEnableOption "declarative traffic classes on a shaped uplink";

    engine = lib.mkOption {
      type = lib.types.enum [
        "htb"
        "cake"
      ];
      default = "htb";
      description = ''
        `htb`: HTB with an fq_codel leaf per class. Numeric guarantees, strict priority between
        classes, and cheap at multi-gigabit rates because it does not split GSO packets.
        `cake`: one CAKE instance in diffserv8 mode. No filters, per-host fairness and a built-in
        AQM, but fixed tin thresholds. It splits GSO frames, which costs about six times the CPU
        of HTB at 4.5 Gbit/s (measured), so from 520 Mbit/s the module adds `no-split-gso`; the
        better choice below a few hundred Mbit/s and on small nodes.
      '';
    };

    uplink = lib.mkOption {
      type = devName;
      example = "ens18";
      description = "The physical device whose egress is shaped.";
    };

    rate = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      example = 4750;
      description = ''
        The MEASURED sustainable egress rate of the uplink in Mbit/s (goodput of several parallel
        TCP streams to a peer in the same site, not the number on the invoice). There is no
        default on purpose: a shaper set above the provider's own limit shapes nothing, and one set
        far below it wastes the link.
      '';
    };

    shaperPercent = lib.mkOption {
      type = lib.types.ints.between 50 100;
      default = 95;
      description = "The shaper runs at this percentage of `rate`, so the queue forms in the host rather than in the provider's.";
    };

    classes = lib.mkOption {
      type = lib.types.attrsOf classType;
      default = { };
      description = ''
        Traffic classes. With `defaults.enable` the five fleet classes (control, database, drbd,
        app, bulk) exist already and their match lists can be extended; their other fields can be
        overridden.
      '';
    };

    defaultClass = lib.mkOption {
      type = lib.types.str;
      default = "app";
      description = "Class of every packet no rule claims.";
    };

    defaults.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Declare the five fleet classes and their usual ports. Turn off to declare every class yourself.";
    };

    slices.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Create nixnet-qos-<class>.slice for every class and classify by cgroup membership first.
        `serviceConfig.Slice = "nixnet-qos-bulk.slice";` is the declarative way to say "this is a
        backup". The classification table requires these slices so their cgroups exist when it loads.
      '';
    };

    tunnels = lib.mkOption {
      type = lib.types.attrsOf tunnelType;
      default = { };
      example = {
        cilium_wg0.rate = 3000;
      };
      description = ''
        Tunnel devices to shape on the inner packet, with the same classes. Header-only rules are
        rendered as tc flower filters, because an eBPF datapath redirects pod traffic straight
        into the tunnel device and netfilter never sees it. Rules that need the socket (cgroup,
        mark) cannot apply here and are refused.
      '';
    };

    dscp = {
      stamp = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Write each class's code point into the packets netfilter sees on the uplink (ECN bits untouched).";
      };
      trustIncoming = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Leave the DSCP of default-class packets alone instead of resetting it to the default class's code point.";
      };
    };

    rttMs = lib.mkOption {
      type = lib.types.ints.between 1 1000;
      default = 40;
      description = ''
        The round-trip time the AQM is tuned for, in milliseconds: the fq_codel interval (CAKE's
        `rtt`), with the target at 5 percent of it. The kernel default of 100 ms suits the open
        internet; a fleet whose critical flows cross a datacentre, and whose bulk flows reach a few
        tens of milliseconds, queues far less with 40. Raise it for a path with a long round trip.
      '';
    };

    memoryLimit = lib.mkOption {
      type = lib.types.ints.positive;
      default = 8;
      description = "MiB of packet memory per fq_codel leaf (HTB) or for the CAKE instance. Lower it on 1 GB nodes.";
    };

    gsoMaxSize = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = ''
        HTB charges a GSO super-packet to its class in one piece, so below roughly 500 Mbit/s one
        64 KiB frame occupies the shaper for many milliseconds. null picks the size that takes
        about 1 ms at the shaped rate and applies it only when that is below 64 KiB; 65536 leaves
        the device untouched. Ignored by CAKE, which splits GSO packets itself.
      '';
    };

    leafArgs = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "target 1ms interval 20ms";
      description = "Extra fq_codel arguments for every HTB leaf.";
    };

    cakeArgs = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "rtt 20ms ack-filter";
      description = "Extra CAKE arguments.";
    };

    table = lib.mkOption {
      type = lib.types.str;
      default = "nixnet-qos";
      description = "Name of the nftables table this module owns.";
    };

    reconcile = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Re-apply when the table or a root qdisc has been replaced behind the module's back.";
      };
      interval = lib.mkOption {
        type = lib.types.str;
        default = "30s";
        description = "systemd time span between checks.";
      };
    };

    rendered = lib.mkOption {
      readOnly = true;
      type = lib.types.attrs;
      description = "The exact text the units run, for review from the build host: `nft`, `tc.<device>` (apply), `tcClear.<device>` and `classIds`.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg.enable && cfg.defaults.enable) {
      nixnet.qos.classes = lib.mapAttrs (
        _: c:
        {
          description = lib.mkDefault c.description;
          priority = lib.mkDefault c.priority;
          share = lib.mkDefault c.share;
          dscp = lib.mkDefault c.dscp;
        }
        // lib.optionalAttrs (c ? match) { inherit (c) match; }
      ) defaultClasses;
    })

    (lib.mkIf cfg.enable {
      assertions =
        let
          allRules = lib.concatMap (c: c.match) (lib.attrValues cfg.classes);
          priorities = map (c: c.priority) (lib.attrValues cfg.classes);
          firewallTable = lib.attrByPath [ "nixnet" "firewall" "table" ] "nixnet" config;
          portOk =
            p: if builtins.isInt p then true else (lib.all (s: lib.toInt s < 65536) (lib.splitString "-" p));
          hasPorts = r: r.ports != [ ] || r.dport != [ ] || r.sport != [ ];
        in
        [
          {
            assertion = cfg.rate != null;
            message = ''
              nixnet.qos.rate is required: the MEASURED sustainable egress rate of ${cfg.uplink} in
              Mbit/s. It has no default because a shaper set above the provider's own limit shapes
              nothing. Measure with parallel iperf3 streams to a peer in the same site.
            '';
          }
          {
            assertion = lib.all (n: builtins.match "[A-Za-z0-9_]+" n != null) (lib.attrNames cfg.classes);
            message = "nixnet.qos: class names become slice names and may use letters, digits and underscores only (a dash is a level of hierarchy to systemd).";
          }
          {
            assertion = cfg.uplink != "";
            message = "nixnet.qos: uplink must name the shaped device.";
          }
          {
            assertion = haveClasses;
            message = "nixnet.qos: defaultClass \"${cfg.defaultClass}\" is not a declared class (declared: ${lib.concatStringsSep ", " (lib.attrNames cfg.classes)}).";
          }
          {
            assertion = lib.length priorities == lib.length (lib.unique priorities);
            message = "nixnet.qos: class priorities must be unique, got ${
              builtins.toJSON (lib.mapAttrs (_: c: c.priority) cfg.classes)
            }.";
          }
          {
            assertion = lib.foldl' (a: c: a + c.share) 0 (lib.attrValues cfg.classes) <= 100;
            message = "nixnet.qos: the class shares add up to more than 100 percent: ${
              builtins.toJSON (lib.mapAttrs (_: c: c.share) cfg.classes)
            }.";
          }
          {
            assertion = lib.all (r: !(hasPorts r) || r.protocol != null) allRules;
            message = "nixnet.qos: a match rule with ports needs a protocol (tcp, udp or sctp).";
          }
          {
            assertion = lib.all (r: r.ports == [ ] || (r.dport == [ ] && r.sport == [ ])) allRules;
            message = "nixnet.qos: `ports` is exclusive with `dport`/`sport` in one rule; write two rules.";
          }
          {
            assertion = lib.all (
              r:
              hasPorts r
              || r.protocol != null
              || r.src != [ ]
              || r.dst != [ ]
              || r.cgroup != null
              || r.mark != null
            ) allRules;
            message = "nixnet.qos: an empty match rule would claim every packet; use defaultClass for that.";
          }
          {
            assertion = lib.all (r: lib.all portOk (r.ports ++ r.dport ++ r.sport)) allRules;
            message = "nixnet.qos: a port range has an end above 65535.";
          }
          {
            assertion = cfg.tunnels == { } || lib.all (r: !(q.needsNetfilter r)) allRules;
            message = ''
              nixnet.qos: tunnels classify with tc filters, which cannot see the socket or the
              mark. A rule using `cgroup` or `mark` has no meaning on a tunnel device; remove
              those rules or the tunnels.
            '';
          }
          {
            assertion = lib.all (t: t.vxlanPort == null || t.rate == null) (lib.attrValues cfg.tunnels);
            message = ''
              nixnet.qos: `vxlanPort` belongs to a label tunnel (no `rate`). A shaped tunnel
              classifies on its own queue, before the encapsulation, and has nothing to recover.
            '';
          }
          {
            assertion = !(lib.hasAttr cfg.uplink cfg.tunnels);
            message = "nixnet.qos: ${cfg.uplink} is the uplink; it cannot also be a tunnel.";
          }
          {
            assertion =
              !(lib.elem cfg.table [
                firewallTable
                "nixnet-overlay"
              ]);
            message = ''
              nixnet.qos.table is "${cfg.table}", which another nixnet module renders into. Both
              replace their table wholesale, so the second to apply would delete the first's rules.
            '';
          }
        ];

      boot.kernelModules = [
        (if cfg.engine == "cake" then "sch_cake" else "sch_htb")
      ]
      ++ lib.optional (cfg.engine == "htb") "sch_fq_codel"
      ++ lib.optionals (cfg.tunnels != { }) [
        "cls_flower"
        "act_skbedit"
        "sch_prio"
        "cls_matchall"
      ];

      nixnet.qos.rendered = lib.mkIf haveClasses {
        nft = nftText;
        tc = lib.mapAttrs (_: d: scriptText d.apply) devices;
        tcClear = lib.mapAttrs (_: d: scriptText d.clear) devices;
        classIds = lib.listToAttrs (map (c: lib.nameValuePair c.name (q.classId cfg.engine c.rank)) ranked);
      };

      systemd.slices = lib.mkIf (cfg.slices.enable && haveClasses) (
        lib.listToAttrs (
          map (
            c:
            lib.nameValuePair "nixnet-qos-${c.name}" {
              description = "nixnet QoS class ${c.name}";
            }
          ) ranked
        )
      );

      systemd.services =
        lib.optionalAttrs haveClasses (
          {
            nixnet-qos-classify = {
              description = "nixnet: QoS classification (table inet ${cfg.table})";
              wantedBy = [ "multi-user.target" ];
              wants = [ "network-pre.target" ];
              before = [ "network-pre.target" ];
              requires = lib.optionals cfg.slices.enable sliceUnits;
              after = lib.optionals cfg.slices.enable sliceUnits;
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = "${pkgs.nftables}/bin/nft -f ${nftFile}";
                ExecStop = "-${pkgs.nftables}/bin/nft delete table inet ${cfg.table}";
                CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];
                AmbientCapabilities = [ "CAP_NET_ADMIN" ];
                NoNewPrivileges = true;
              };
            };
          }
          // lib.mapAttrs' (
            dev: d:
            lib.nameValuePair "nixnet-qos-${dev}" {
              description = "nixnet: QoS shaper on ${dev} (${cfg.engine})";
              bindsTo = [ (deviceUnitOf dev) ];
              after = [ (deviceUnitOf dev) ];
              # The device's own unit pulls this one in whenever the device appears, at boot or
              # later. Only the uplink is also wanted by the target: a tunnel device that a CNI
              # creates after boot must not leave a start job waiting for it.
              wantedBy = [
                (deviceUnitOf dev)
              ]
              ++ lib.optional (dev == cfg.uplink) "multi-user.target";
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = "${applyScript d}/bin/nixnet-qos-apply";
                ExecStop = "${clearScript d}/bin/nixnet-qos-clear";
                CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];
                AmbientCapabilities = [ "CAP_NET_ADMIN" ];
                NoNewPrivileges = true;
                RuntimeDirectory = "nixnet-qos";
                RuntimeDirectoryPreserve = true;
              };
            }
          ) devices
        )
        // lib.optionalAttrs (cfg.reconcile.enable && haveClasses) {
          nixnet-qos-reconcile = {
            description = "nixnet: repair QoS state that something replaced";
            serviceConfig = {
              Type = "oneshot";
              ExecStart = "${reconcile}/bin/nixnet-qos-reconcile";
            };
          };
        };

      systemd.timers.nixnet-qos-reconcile = lib.mkIf (cfg.reconcile.enable && haveClasses) {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = cfg.reconcile.interval;
          OnUnitActiveSec = cfg.reconcile.interval;
        };
      };

      environment.systemPackages = [
        pkgs.iproute2
        pkgs.nftables
      ];
    })
  ];
}
