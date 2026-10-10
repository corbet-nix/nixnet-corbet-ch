# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/vm/qos-encap-facts.nix -- QOS-4.
#
# What survives encapsulation? Where a class has to be decided hangs on three kernel facts that
# are usually quoted from memory and are wrong often enough to matter: does the outer header copy
# the inner DSCP, and do the skb's priority and mark reach the outer packet's trip through the
# uplink qdisc? So: stamp an inner packet with DSCP 46, mark 0x55 and priority 7:a in the output
# hook, send it through each kind of tunnel, and count what the OUTER packet still carries when it
# passes the postrouting hook of the uplink. The table is printed (QOSOBS lines) and pinned; if a
# kernel update changes a row, this test fails by name instead of a latency chart drifting.
{ pkgs }:

let
  lib = pkgs.lib;
  keys = {
    a = {
      private = "yAOEtupYmQKUpxuQw2uuPVYN4AHbuiLFYbnoRGD/wl8=";
      public = "EAeLINHF0iu3LakRgQwNsBbwI3JPlorLpVqff8LDRjg=";
    };
    b = {
      private = "cG5a9C166gLQrPqDhBR4tji2EKxeX6mzHSw8PvNl/FY=";
      public = "tsV58S7om/cjbEz09+F0wJwq0Msyaq8CmE9iMunUlQY=";
    };
  };
  espKey1 = "0x4a506a794f574265564551694d6537a1b2c3d4e5";
  espKey2 = "0x6b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e";

  # The four outer packet shapes: name, how to recognise the outer packet at postrouting.
  tunnels = [
    {
      name = "vxlan-tos-inherit";
      outer = "udp dport 4789";
    }
    {
      name = "vxlan-default";
      outer = "udp dport 4790";
    }
    {
      name = "wireguard";
      outer = "udp dport 51820";
    }
    {
      name = "ipsec-esp-tunnel";
      outer = "ip protocol esp";
    }
  ];
  slug = t: builtins.replaceStrings [ "-" ] [ "_" ] t.name;

  counters = lib.concatMapStringsSep "\n" (
    t:
    lib.concatMapStringsSep "\n" (k: "    counter ${slug t}_${k} {}") [
      "all"
      "dscp"
      "mark"
      "prio"
    ]
  ) tunnels;
  postRules = lib.concatMapStringsSep "\n" (t: ''
    oifname "eth1" ${t.outer} counter name ${slug t}_all
    oifname "eth1" ${t.outer} ip dscp 0x2e counter name ${slug t}_dscp
    oifname "eth1" ${t.outer} meta mark 0x55 counter name ${slug t}_mark
    oifname "eth1" ${t.outer} meta priority 7:a counter name ${slug t}_prio
  '') tunnels;

  obs = pkgs.writeText "obs.nft" ''
    table inet obs {
    ${counters}
      chain stamp {
        type filter hook output priority mangle; policy accept;
        oifname { "vx-inh", "vx-def", "wg0" } ip dscp set 0x2e meta mark set 0x55 meta priority set 7:a
        ip daddr 10.20.2.1 ip dscp set 0x2e meta mark set 0x55 meta priority set 7:a
      }
      chain observe {
        type filter hook postrouting priority 100; policy accept;
    ${postRules}
      }
    }
  '';

  node =
    me: peer: myIp: peerIp: myIdx: baseline:
    { ... }:
    {
      imports = [ baseline ];
      virtualisation.vlans = [ 1 ];
      networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
        {
          address = myIp;
          prefixLength = 24;
        }
      ];
      networking.wireguard.interfaces.wg0 = {
        ips = [ "10.9.0.${myIdx}/24" ];
        privateKey = keys.${me}.private;
        listenPort = 51820;
        peers = [
          {
            publicKey = keys.${peer}.public;
            allowedIPs = [ "10.9.0.${if myIdx == "1" then "2" else "1"}/32" ];
            endpoint = "${peerIp}:51820";
          }
        ];
      };
    };
in
{
  name = "qos-encap-facts";
  behaviours = [ "QOS-4" ];

  test =
    { modules, baseline }:
    {
      name = "nixnet-qos-encap-facts";

      nodes = {
        a = node "a" "b" "192.168.1.1" "192.168.1.2" "1" baseline;
        b = node "b" "a" "192.168.1.2" "192.168.1.1" "2" baseline;
      };

      testScript = ''
        import json

        start_all()
        for m in (a, b):
            m.wait_for_unit("multi-user.target")
            m.wait_for_unit("wireguard-wg0.service")

        # The tunnels the kernel builds natively. Mirror images on both machines.
        def tunnels(m, me, peer, idx):
            m.succeed(f"ip link add vx-inh type vxlan id 10 local {me} remote {peer} dstport 4789 tos inherit")
            m.succeed(f"ip link add vx-def type vxlan id 11 local {me} remote {peer} dstport 4790")
            m.succeed(f"ip addr add 10.30.1.{idx}/24 dev vx-inh && ip link set vx-inh up")
            m.succeed(f"ip addr add 10.31.1.{idx}/24 dev vx-def && ip link set vx-def up")
            # IPsec tunnel mode, static keys: inner 10.20.x.1 <-> 10.20.y.1 carried in ESP.
            m.succeed(f"ip addr add 10.20.{idx}.1/32 dev lo")
            for spi, key, src, dst, rid in (("0x1001", "${espKey1}", "192.168.1.1", "192.168.1.2", 1), ("0x1002", "${espKey2}", "192.168.1.2", "192.168.1.1", 2)):
                m.succeed(f"ip xfrm state add src {src} dst {dst} proto esp spi {spi} reqid {rid} mode tunnel aead 'rfc4106(gcm(aes))' {key} 128")

        tunnels(a, "192.168.1.1", "192.168.1.2", 1)
        tunnels(b, "192.168.1.2", "192.168.1.1", 2)
        a.succeed("ip xfrm policy add src 10.20.1.1/32 dst 10.20.2.1/32 dir out tmpl src 192.168.1.1 dst 192.168.1.2 proto esp reqid 1 mode tunnel")
        a.succeed("ip xfrm policy add src 10.20.2.1/32 dst 10.20.1.1/32 dir in tmpl src 192.168.1.2 dst 192.168.1.1 proto esp reqid 2 mode tunnel")
        b.succeed("ip xfrm policy add src 10.20.2.1/32 dst 10.20.1.1/32 dir out tmpl src 192.168.1.2 dst 192.168.1.1 proto esp reqid 2 mode tunnel")
        b.succeed("ip xfrm policy add src 10.20.1.1/32 dst 10.20.2.1/32 dir in tmpl src 192.168.1.1 dst 192.168.1.2 proto esp reqid 1 mode tunnel")
        a.succeed("ip route add 10.20.2.1/32 via 192.168.1.2 src 10.20.1.1")
        b.succeed("ip route add 10.20.1.1/32 via 192.168.1.1 src 10.20.2.1")

        targets = {
            "vxlan-tos-inherit": "ping -c1 -W5 10.30.1.2",
            "vxlan-default": "ping -c1 -W5 10.31.1.2",
            "wireguard": "ping -c1 -W5 10.9.0.2",
            "ipsec-esp-tunnel": "ping -c1 -W5 -I 10.20.1.1 10.20.2.1",
        }

        # Warm every path (ARP, WireGuard handshake, ESP), THEN install the observer, so the
        # counters see only data packets.
        for cmd in targets.values():
            a.succeed(cmd)
        a.succeed("nft -f ${obs}")
        for cmd in targets.values():
            a.succeed(cmd.replace("-c1", "-c5 -i 0.2"))

        counts = json.loads(a.succeed("nft -j list counters table inet obs"))["nftables"]
        got = {}
        for item in counts:
            c = item.get("counter")
            if c:
                got[c["name"]] = c["packets"]

        facts = {}
        for name in targets:
            s = name.replace("-", "_")
            allp = got[f"{s}_all"]
            facts[name] = {k: got[f"{s}_{k}"] for k in ("dscp", "mark", "prio")}
            facts[name]["all"] = allp
            print(f"QOSOBS {name}: outer packets={allp} dscp46={facts[name]['dscp']} mark0x55={facts[name]['mark']} priority7:a={facts[name]['prio']}")
            assert allp >= 5, f"{name}: the tunnel carried nothing: {got}"

        def kept(name, k):
            # The ping stream is five packets; a VXLAN device also encapsulates the odd ARP/ND
            # frame, which is never stamped, so "kept" means all five of ours carried it.
            return facts[name][k] >= 5

        def lost(name, k):
            return facts[name][k] == 0

        # THE PINNED ROWS. Each is a decision in docs/qos.md.
        assert kept("vxlan-tos-inherit", "dscp") and kept("vxlan-tos-inherit", "mark") and kept("vxlan-tos-inherit", "prio"), facts
        assert lost("vxlan-default", "dscp") and kept("vxlan-default", "mark") and kept("vxlan-default", "prio"), facts
        assert lost("wireguard", "dscp") and lost("wireguard", "mark") and lost("wireguard", "prio"), facts
        assert kept("ipsec-esp-tunnel", "dscp") and kept("ipsec-esp-tunnel", "prio"), facts
      '';
    };
}
