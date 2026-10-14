# SPDX-License-Identifier: MIT OR Apache-2.0
# lib/qos.nix -- the pure half of nixnet.qos: class bookkeeping, and the rendering of the
# nftables classification table and the tc command lines. It reads no NixOS option and starts
# nothing, so the same text can be inspected from the build host (`nixnet.qos.rendered`), asserted
# on in an eval check, and replayed by hand on a machine whose declared configuration must not
# change (a measurement window on a live node).
#
# THE MODEL, in one paragraph. A host has a few TRAFFIC CLASSES, ranked by priority. Every packet
# leaving a shaped device belongs to exactly one class. The class is carried to the scheduler in
# `skb->priority` (major = the root qdisc handle `1:`, minor = the class), because that is the one
# per-packet label both schedulers read directly: HTB resolves it to a class with no filter at all,
# and CAKE resolves it to a tin. DSCP is a second, separate stamp for the benefit of the next hop;
# it never drives local scheduling, so an application cannot promote itself with a TOS byte.
{ lib }:

rec {
  # ── DSCP code points ──────────────────────────────────────────────────────────────────────────
  # RFC 2474/2597/3662/4594/8622 names. `le` is RFC 8622 Lower Effort.
  dscpNames = {
    cs0 = 0;
    le = 1;
    cs1 = 8;
    af11 = 10;
    af12 = 12;
    af13 = 14;
    cs2 = 16;
    af21 = 18;
    af22 = 20;
    af23 = 22;
    cs3 = 24;
    af31 = 26;
    af32 = 28;
    af33 = 30;
    cs4 = 32;
    af41 = 34;
    af42 = 36;
    af43 = 38;
    cs5 = 40;
    va = 44;
    ef = 46;
    cs6 = 48;
    cs7 = 56;
  };

  toDscp = v: if builtins.isInt v then v else dscpNames.${v};

  # ── Small helpers ─────────────────────────────────────────────────────────────────────────────
  hex = lib.toHexString;

  # A cgroup path's depth is what `socket cgroupv2 level N` wants.
  cgroupLevel = path: builtins.length (lib.filter (s: s != "") (lib.splitString "/" path));

  isV6 = a: lib.hasInfix ":" a;

  # systemd reads every dash in a slice name as a level of hierarchy, so nixnet-qos-bulk.slice is
  # the grandchild of nixnet.slice. The nft rule has to name the cgroup as it really is.
  sliceCgroup = name: "nixnet.slice/nixnet-qos.slice/nixnet-qos-${name}.slice";

  maxInt = a: b: if a > b then a else b;
  minInt = a: b: if a < b then a else b;
  ceilDiv = a: b: (a + b - 1) / b;

  # ── Classes ───────────────────────────────────────────────────────────────────────────────────
  # `classes` is the attrset the module holds. Ranks are 1..n in priority order (1 = served first).
  rankClasses =
    classes:
    lib.imap1 (rank: c: c // { inherit rank; }) (
      lib.sort (a: b: a.priority < b.priority) (
        lib.mapAttrsToList (name: c: c // { inherit name; }) classes
      )
    );

  # The class minor each engine uses.
  #   htb  : 0x11, 0x12, ... -- any number; 0x1 is the root class.
  #   cake : the TIN NUMBER the priority selects, 1-based, where tin n is index n-1 of CAKE's
  #          diffserv8 table and a HIGHER index is served first. Rank 1 (most important) therefore
  #          takes minor 8.
  classMinor = engine: rank: if engine == "cake" then 9 - rank else 16 + rank;

  classId = engine: rank: "1:${hex (classMinor engine rank)}";

  # ── Match rules ───────────────────────────────────────────────────────────────────────────────
  # One user rule is an AND of its fields; a field holding a list is an OR over its elements. The
  # only places a rule fans out into several concrete matches are `ports` (source OR destination
  # port) and an unqualified address family (an IPv4 AND an IPv6 form). `variants` computes that
  # fan-out once so the nft renderer and the tc renderer cannot disagree about it.
  portAlternatives =
    rule:
    if rule.ports != [ ] then
      [
        {
          sport = [ ];
          dport = rule.ports;
        }
        {
          sport = rule.ports;
          dport = [ ];
        }
      ]
    else
      [
        {
          sport = rule.sport;
          dport = rule.dport;
        }
      ];

  familyAlternatives =
    rule:
    let
      pick = fam: addrs: lib.filter (a: (isV6 a) == (fam == 6)) addrs;
      mk = fam: {
        inherit fam;
        src = pick fam rule.src;
        dst = pick fam rule.dst;
      };
      ok = v: (rule.src == [ ] || v.src != [ ]) && (rule.dst == [ ] || v.dst != [ ]);
    in
    if rule.src == [ ] && rule.dst == [ ] then
      [
        {
          fam = null;
          src = [ ];
          dst = [ ];
        }
      ]
    else
      lib.filter ok [
        (mk 4)
        (mk 6)
      ];

  variants =
    rule:
    lib.concatMap (
      fa:
      map (
        pa:
        {
          inherit (rule)
            protocol
            cgroup
            mark
            markMask
            ;
        }
        // fa
        // pa
      ) (portAlternatives rule)
    ) (familyAlternatives rule);

  # Rules that need the socket or the skb (cgroup, mark) can only be evaluated by netfilter. Rules
  # that read headers only can be evaluated by netfilter or by a tc classifier.
  needsNetfilter = rule: rule.cgroup != null || rule.mark != null;

  # ── nftables ──────────────────────────────────────────────────────────────────────────────────
  nftSet = xs: "{ ${lib.concatStringsSep ", " (map toString xs)} }";

  nftExpr =
    v:
    let
      l3 = if v.fam == 6 then "ip6" else "ip";
    in
    lib.concatStringsSep " " (
      lib.filter (s: s != "") [
        (lib.optionalString (
          v.cgroup != null
        ) ''socket cgroupv2 level ${toString (cgroupLevel v.cgroup)} "${v.cgroup}"'')
        (lib.optionalString (v.mark != null) (
          if v.markMask == 4294967295 then
            "meta mark ${toString v.mark}"
          else
            "meta mark & ${toString v.markMask} == ${toString v.mark}"
        ))
        (lib.optionalString (v.src != [ ]) "${l3} saddr ${nftSet v.src}")
        (lib.optionalString (v.dst != [ ]) "${l3} daddr ${nftSet v.dst}")
        (lib.optionalString (
          v.protocol != null && v.sport == [ ] && v.dport == [ ]
        ) "meta l4proto ${v.protocol}")
        (lib.optionalString (v.sport != [ ]) "${v.protocol} sport ${nftSet v.sport}")
        (lib.optionalString (v.dport != [ ]) "${v.protocol} dport ${nftSet v.dport}")
      ]
    );

  # ── Packets inside VXLAN ──────────────────────────────────────────────────────────────────────
  # A datapath that hands a cleartext VXLAN packet back to the stack through an INGRESS redirect
  # (Cilium with IPsec: bpf_redirect(cilium_net, BPF_F_INGRESS), so that XFRM can encrypt it) loses
  # the packet's `skb->priority`: dev_forward_skb() sets it to 0 before the packet is routed again,
  # whatever `net.ipv4.ip_forward_update_priority` says (QOS-7 measures both). The label put on the
  # inner packet by the tunnel device is gone by the time the `forward` hook sees the outer packet,
  # so that hook reads the inner header itself. Offsets are in BITS from the start of the outer UDP
  # header, which is where nftables' `@th` points: UDP header 8 bytes, VXLAN header 8, inner
  # Ethernet header 14, then a 20 byte IPv4 header. Only that layout is matched; an inner packet
  # with IP options, any IPv6 inner packet and any other inner frame fall through to the default
  # class instead of being misread.
  vxlanInner = {
    ethertype = 224; # 28 bytes in: the inner frame is IPv4 (0x0800)
    versionIhl = 240; # byte 30: 0x45, IPv4 with a 20 byte header
    protocol = 312; # byte 39
    sport = 400; # byte 50, first two bytes of the inner TCP/UDP/SCTP header
    dport = 416; # byte 52
  };
  protocolNumber = {
    tcp = 6;
    udp = 17;
    sctp = 132;
  };

  # One concrete match (a `variants` entry without addresses) of a rule, read from inside the
  # VXLAN packets sent to `port`. Addresses are not matched: the rule's `src`/`dst` name hosts of
  # the OUTER header, and the inner packet carries pod addresses.
  vxlanInnerExpr =
    port: v:
    lib.concatStringsSep " " (
      lib.filter (s: s != "") [
        "udp dport ${toString port}"
        "@th,${toString vxlanInner.ethertype},16 0x0800"
        "@th,${toString vxlanInner.versionIhl},8 0x45"
        "@th,${toString vxlanInner.protocol},8 ${toString protocolNumber.${v.protocol}}"
        (lib.optionalString (v.sport != [ ]) "@th,${toString vxlanInner.sport},16 ${nftSet v.sport}")
        (lib.optionalString (v.dport != [ ]) "@th,${toString vxlanInner.dport},16 ${nftSet v.dport}")
      ]
    );

  # The table. Classification is "first match wins, in class priority order": slice membership
  # (an explicit declaration) first, then the match rules, then the default class. A packet that
  # already carries one of OUR class ids -- the outer pass of a tunnel that preserves
  # `skb->priority`, or an application using SO_PRIORITY deliberately -- is left alone.
  #
  # TWO HOOKS, because the socket expression (cgroup membership) is only valid in prerouting,
  # input and output -- a postrouting chain that so much as jumps to a chain containing it is
  # refused by the kernel with EOPNOTSUPP. Locally generated packets (including the outer packets
  # of every tunnel) are classified in `output`, with the cgroup rules; packets this host merely
  # routes are classified in `forward`, header rules only.
  mkNft =
    {
      table,
      uplink,
      engine,
      classes, # ranked
      defaultClass, # ranked entry
      slices, # bool
      stamp, # bool
      trustIncoming, # bool
      vxlanPorts ? [ ], # UDP ports of VXLAN tunnels whose inner header the forward hook reads
    }:
    let
      id = c: classId engine c.rank;
      dscpHex = c: "0x${hex (toDscp c.dscp)}";
      rulesOf =
        keep: c:
        map (v: "${nftExpr v} counter meta priority set ${id c} return") (
          lib.concatMap variants (lib.filter keep c.match)
        );
      sliceRules = lib.optionals slices (
        map (
          c: ''socket cgroupv2 level 3 "${sliceCgroup c.name}" counter meta priority set ${id c} return''
        ) classes
      );
      outRules = sliceRules ++ lib.concatMap (rulesOf (_: true)) classes;
      # Header rules of the class, read from inside the VXLAN packets that this host forwards.
      innerRulesOf =
        c:
        lib.concatMap (
          port:
          map (v: "${vxlanInnerExpr port v} counter meta priority set ${id c} return") (
            lib.filter (v: v.fam == null && v.protocol != null) (
              lib.concatMap variants (lib.filter (r: r.cgroup == null && r.mark == null) c.match)
            )
          )
        ) vxlanPorts;
      fwdRules = lib.concatMap (c: rulesOf (r: r.cgroup == null) c ++ innerRulesOf c) classes;
      stampClasses = lib.filter (c: !(trustIncoming && c.name == defaultClass.name)) classes;
      stampRules = lib.concatMap (c: [
        "meta priority ${id c} ip dscp set ${dscpHex c}"
        "meta priority ${id c} ip6 dscp set ${dscpHex c}"
      ]) stampClasses;
      block = lines: lib.concatMapStringsSep "\n" (l: "    ${l}") lines;
      hook = name: chain: ''
        chain ${name} {
            type filter hook ${name} priority mangle; policy accept;
            oifname != "${uplink}" return
            meta priority and 0xffff0000 != 0x10000 jump ${chain}
        ${lib.optionalString stamp "    jump stamp"}
          }'';
    in
    ''
      add table inet ${table}
      delete table inet ${table}
      table inet ${table} {
        chain classify_out {
      ${block (outRules ++ [ "meta priority set ${id defaultClass}" ])}
        }
        chain classify_fwd {
      ${block (fwdRules ++ [ "meta priority set ${id defaultClass}" ])}
        }
      ${lib.optionalString stamp ''
          chain stamp {
        ${block stampRules}
          }
      ''}
        ${hook "output" "classify_out"}
        ${hook "forward" "classify_fwd"}
      }
    '';

  # ── tc ────────────────────────────────────────────────────────────────────────────────────────
  # One flower filter per concrete match. Flower takes one value per key, so lists fan out here.
  # A tc priority belongs to ONE protocol ("Protocol mismatch for filter with specified priority"),
  # so a class's IPv4 filters take prio base+10*rank and its IPv6 filters base+10*rank+1.
  filterPrio =
    {
      base,
      rank,
      proto,
    }:
    base + rank * 10 + (if proto == "ipv6" then 1 else 0);

  flowerLines =
    {
      dev,
      attach, # where the filter hangs, "parent 1:" on the root qdisc
      base,
      rank,
      target,
      rule,
    }:
    lib.concatMap (
      v:
      let
        protos =
          if v.fam == null then
            [
              "ip"
              "ipv6"
            ]
          else if v.fam == 6 then
            [ "ipv6" ]
          else
            [ "ip" ];
        opt = xs: if xs == [ ] then [ null ] else xs;
        one = key: val: lib.optionalString (val != null) "${key} ${toString val} ";
      in
      lib.concatMap (
        proto:
        lib.concatMap (
          s:
          lib.concatMap (
            d:
            lib.concatMap (
              sp:
              map (
                dp:
                "tc filter add dev ${dev} ${attach} protocol ${proto} prio ${
                  toString (filterPrio {
                    inherit base rank proto;
                  })
                } flower "
                + (one "ip_proto" v.protocol)
                + (one "src_ip" s)
                + (one "dst_ip" d)
                + (one "src_port" sp)
                + (one "dst_port" dp)
                + target
              ) (opt v.dport)
            ) (opt v.sport)
          ) (opt v.dst)
        ) (opt v.src)
      ) protos
    ) (variants rule);

  # Everything tc needs for ONE device.
  #
  #   mode = "shape"  a root qdisc (HTB with fq_codel leaves, or CAKE) at `rateKbit`. With
  #                   `classify` it also carries flower filters for header-only rules -- the right
  #                   choice on a tunnel device, where netfilter never sees the packet because an
  #                   eBPF datapath redirected it. On the uplink the nft table has already
  #                   labelled the packet, so no filters.
  #   mode = "label"  no rate: a `prio` root qdisc that only HOLDS the same flower filters, whose
  #                   action sets `skb->priority` on the inner packet, so a tunnel that PRESERVES the
  #                   priority (VXLAN, IPsec) carries the class to the uplink's qdisc. It is a
  #                   qdisc and not a clsact filter on purpose: when a CNI attaches tcx programs to
  #                   the device, the kernel runs them first and skips legacy tc filters if one
  #                   returns TC_ACT_OK (measured on Cilium: the device transmitted every packet
  #                   and the filters matched none), whereas the qdisc comes after that hook.
  mkTc =
    {
      dev,
      engine,
      mode, # "shape" or "label"
      rateKbit,
      classes, # ranked
      defaultClass, # ranked entry
      classify, # bool, shape mode only
      memoryBytes,
      rttMs,
      leafArgs,
      cakeArgs,
      gsoMax, # null or bytes
    }:
    let
      rateBps = rateKbit * 125; # bytes per second
      burst = maxInt 6000 (rateBps / 2000); # half a millisecond of the shaped rate, four packets at least
      id = c: classId engine c.rank;
      minor = c: hex (classMinor engine c.rank);
      headerRules = c: lib.filter (r: !(needsNetfilter r)) c.match;

      gso = lib.optionals (gsoMax != null) [
        # The previous value is kept under /run so the unit's stop restores exactly it.
        "mkdir -p /run/nixnet-qos"
        ''ip -d link show dev ${dev} | sed -n 's/.* gso_max_size \([0-9]*\).*/\1/p' > /run/nixnet-qos/${dev}.gso''
        "ip link set dev ${dev} gso_max_size ${toString gsoMax} gso_ipv4_max_size ${toString gsoMax}"
      ];

      htb = [
        "tc qdisc replace dev ${dev} root handle 1: htb default ${minor defaultClass} r2q ${toString (maxInt 1 (ceilDiv rateBps 60000))}"
        "tc class replace dev ${dev} parent 1: classid 1:1 htb rate ${toString rateKbit}kbit ceil ${toString rateKbit}kbit burst ${toString burst} cburst ${toString burst} quantum 60000"
      ]
      ++ lib.concatMap (c: [
        "tc class replace dev ${dev} parent 1:1 classid ${id c} htb rate ${
          toString (maxInt 8 (rateKbit * c.share / 100))
        }kbit ceil ${toString rateKbit}kbit burst ${toString burst} cburst ${toString burst} prio ${toString (c.priority - 1)} quantum 60000"
        "tc qdisc replace dev ${dev} parent ${id c} handle ${minor c}: fq_codel limit 4096 memory_limit ${toString memoryBytes} target ${toString (rttMs * 50)}us interval ${toString rttMs}ms ecn ${leafArgs}"
      ]) classes;

      # CAKE splits every GSO frame into MTU-sized packets so that flow queueing sees real packets.
      # Measured on a 4-vCPU Zen 5 guest at 4.56 Gbit/s, that costs 70 percent of the machine and
      # tops out at 3.7 Gbit/s; without it the same shaper holds 4.35 Gbit/s at 12 percent. Where a
      # whole 64 KiB frame takes about a millisecond or less on the wire the split buys nothing.
      cakeSplit = if rateKbit >= 520000 then "no-split-gso" else "";

      cake = [
        "tc qdisc replace dev ${dev} root handle 1: cake bandwidth ${toString rateKbit}kbit diffserv8 rtt ${toString rttMs}ms memlimit ${toString memoryBytes} ${cakeSplit} ${cakeArgs}"
      ];

      # HTB looks at `skb->priority` BEFORE it runs its filters, so a filter that sets the priority
      # cannot also select the class for the packet in hand: it names the class with `classid` and
      # sets the priority as well, for whatever the tunnel does with it afterwards. CAKE runs its
      # filters first and then reads the priority, so the action alone does both.
      shapeTarget =
        c:
        if engine == "cake" then
          "action skbedit priority ${id c}"
        else
          "classid ${id c} action skbedit priority ${id c}";

      shapeFilters = lib.optionals classify (
        [ "tc filter del dev ${dev} parent 1: 2>/dev/null || true" ]
        ++ lib.concatMap (
          c:
          lib.concatMap (
            rule:
            flowerLines {
              inherit dev rule;
              attach = "parent 1:";
              base = 0;
              rank = c.rank;
              target = shapeTarget c;
            }
          ) (headerRules c)
        ) classes
        ++
          lib.optional (engine == "cake")
            "tc filter add dev ${dev} parent 1: protocol all prio 9000 matchall action skbedit priority ${id defaultClass}"
      );

      labelFilters = [
        "tc qdisc replace dev ${dev} root handle 1: prio bands 2 priomap 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0"
        "tc filter del dev ${dev} parent 1: 2>/dev/null || true"
      ]
      ++ lib.concatMap (
        c:
        lib.concatMap (
          rule:
          flowerLines {
            inherit dev rule;
            attach = "parent 1:";
            base = 0;
            rank = c.rank;
            target = "action skbedit priority ${id c}";
          }
        ) (headerRules c)
      ) classes;
    in
    if mode == "label" then
      {
        apply = labelFilters;
        clear = [ "tc qdisc del dev ${dev} root 2>/dev/null || true" ];
      }
    else
      {
        apply = gso ++ (if engine == "cake" then cake else htb) ++ shapeFilters;
        clear = [
          "tc qdisc del dev ${dev} root 2>/dev/null || true"
        ]
        ++ lib.optional (gsoMax != null) ''
          if [ -s /run/nixnet-qos/${dev}.gso ]; then
            g=$(cat /run/nixnet-qos/${dev}.gso)
            ip link set dev ${dev} gso_max_size "$g" gso_ipv4_max_size "$g" 2>/dev/null || true
            rm -f /run/nixnet-qos/${dev}.gso
          fi
        '';
      };

  # The segment size at which one super-packet takes about a millisecond at the shaped rate. HTB
  # (unlike CAKE, which splits GSO) charges a super-packet to its class in one piece, so at low
  # rates a single 64 KiB TSO frame would hold the whole link for tens of milliseconds. Above
  # roughly 520 Mbit/s the limit exceeds 64 KiB and nothing is changed.
  autoGsoMax =
    rateKbit:
    let
      v = maxInt 3028 (rateKbit * 125 / 1000);
    in
    if v >= 65536 then null else v;
}
