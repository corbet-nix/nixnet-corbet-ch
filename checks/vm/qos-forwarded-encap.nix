# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/vm/qos-forwarded-encap.nix -- QOS-7.
#
# The combined path of a Cilium node with IPsec over VXLAN, as far as a two-VM test can build it:
#
#   socket -> vx0 (VXLAN) -> uplink egress -> bpf_redirect(cilium_net, BPF_F_INGRESS) ->
#   cilium_net receive -> IPv4 forward -> XFRM (ESP) -> uplink qdisc
#
# The tunnel device labels the inner packet (the module's own `prio` qdisc and flower filters), the
# VXLAN driver keeps the label on the outer packet, and a REAL eBPF program on the uplink's egress
# does what Cilium's `ipsec_maybe_redirect_to_encrypt` does: mark, address the frame to cilium_net,
# redirect to its ingress. QOS-4 proved each hop alone; this is the first test that joins them, and
# it found what none of them could: the kernel clears skb->priority inside that redirect
# (dev_forward_skb), so the label never reaches the uplink on this path, and
# `net.ipv4.ip_forward_update_priority` has nothing left to preserve.
#
# So the test pins three things, in one VM and with one eBPF program:
#   1. the label exists on the outer packet before the redirect, and is 0 after it, for BOTH
#      values of the sysctl (a kernel that stops clearing it fails this test by name);
#   2. with `tunnels.vx0.vxlanPort` declared the forward hook reads the inner header, and each
#      inner class arrives in its own uplink class;
#   3. the same configuration without the option (a NixOS specialisation, same machine, same eBPF)
#      queues the traffic in the default class, whatever the sysctl says: the control.
#
# What it cannot reproduce of Cilium: the real BPF programs (identity, node id and SPI in the mark,
# policy and tunnel-endpoint maps, tcx attachment instead of cls_bpf), the metadata-mode
# `cilium_vxlan` device (a classic VXLAN device with a static remote stands in; the module's label
# machinery is identical), pods and veth pairs behind it (a local socket stands in), and the
# production kernel (the test runs the nixpkgs kernel of the pinned input). The redirect helper,
# the XFRM policy lookup on the forwarded packet and the uplink qdisc are the real ones.
{ pkgs }:
let
  lib = pkgs.lib;
  vxlanPort = 8472;
  netIfindex = 41;
  hostIfindex = 40;
  netMac = "02:00:00:00:00:41";
  hostMac = "02:00:00:00:00:40";
  macInit = mac: lib.concatMapStringsSep ", " (b: "0x${b}") (lib.splitString ":" mac);
  # Disposable public test fixtures, never production keys.
  keyAB = "0x4a506a794f574265564551694d6537a1b2c3d4e5";
  keyBA = "0x6b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e";

  redirectObj = pkgs.stdenv.mkDerivation {
    name = "qos-forwarded-encap-bpf";
    dontUnpack = true;
    hardeningDisable = [ "all" ];
    nativeBuildInputs = [ pkgs.llvmPackages.clang-unwrapped ];
    buildPhase = ''
      clang -O2 -Wall -Werror -target bpf \
        -DNET_IFINDEX=${toString netIfindex} -DNET_MAC='${macInit netMac}' \
        -DVXLAN_PORT=${toString vxlanPort} -DENCRYPT_MARK=0x200 \
        -I${lib.getDev pkgs.libbpf}/include -I${pkgs.linuxHeaders}/include \
        -c ${./qos-forwarded-encap.bpf.c} -o redirect.o
    '';
    installPhase = "install -D redirect.o $out/redirect.o";
  };

  server = pkgs.writeText "qos-echo-server.py" ''
    import socket, threading
    def serve(port):
        s = socket.socket()
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("0.0.0.0", port))
        s.listen()
        while True:
            c, _ = s.accept()
            def echo(c=c):
                with c:
                    while data := c.recv(64):
                        c.sendall(data)
            threading.Thread(target=echo, daemon=True).start()
    for p in (5432, 6443, 9999):
        threading.Thread(target=serve, args=(p,), daemon=True).start()
    threading.Event().wait()
  '';
  probe = pkgs.writeText "qos-probe.py" ''
    import socket, sys
    with socket.create_connection(("10.8.0.2", int(sys.argv[1])), timeout=5) as s:
        s.settimeout(5)
        for _ in range(20):
            s.sendall(b"x")
            assert s.recv(1) == b"x"
        s.shutdown(socket.SHUT_WR)
        assert s.recv(1) == b""
  '';

  # Class ids of the default HTB classes: control 1:11, database 1:12, app 1:14.
  classes = [
    "1:11"
    "1:12"
    "1:14"
  ];
  slug = c: lib.replaceStrings [ ":" ] [ "_" ] c;
  perClass = f: lib.concatMapStringsSep "\n" f classes;
  observations = pkgs.writeText "qos-forward-observations.nft" ''
    table inet qos_observe {
      counter out_all {}
      counter redir_all {}
      counter redir_zero {}
      counter esp_all {}
      ${perClass (c: "counter out_${slug c} {}")}
      ${perClass (c: "counter fwd_in_${slug c} {}")}
      counter fwd_in_zero {}
      ${perClass (c: "counter fwd_out_${slug c} {}")}
      ${perClass (c: "counter esp_${slug c} {}")}
      # The outer packet as it leaves the tunnel device and enters the uplink's egress path,
      # after the module's own output chain (priority mangle, -150).
      chain out {
        type filter hook output priority -100; policy accept;
        oifname "eth1" udp dport ${toString vxlanPort} counter name out_all
        ${perClass (
          c: ''oifname "eth1" udp dport ${toString vxlanPort} meta priority ${c} counter name out_${slug c}''
        )}
      }
      # Re-entry through the ingress redirect, before anything else touches the packet.
      chain redir {
        type filter hook prerouting priority -300; policy accept;
        iifname "cilium_net" udp dport ${toString vxlanPort} counter name redir_all
        iifname "cilium_net" udp dport ${toString vxlanPort} meta priority 0 counter name redir_zero
      }
      # Around the module's forward chain (priority mangle, -150).
      chain fwd_in {
        type filter hook forward priority -151; policy accept;
        iifname "cilium_net" oifname "eth1" udp dport ${toString vxlanPort} meta priority 0 counter name fwd_in_zero
        ${perClass (
          c:
          ''iifname "cilium_net" oifname "eth1" udp dport ${toString vxlanPort} meta priority ${c} counter name fwd_in_${slug c}''
        )}
      }
      chain fwd_out {
        type filter hook forward priority 0; policy accept;
        ${perClass (
          c:
          ''iifname "cilium_net" oifname "eth1" udp dport ${toString vxlanPort} meta priority ${c} counter name fwd_out_${slug c}''
        )}
      }
      # The encrypted packet, with the priority it will be queued under.
      chain uplink_post {
        type filter hook postrouting priority 100; policy accept;
        oifname "eth1" meta l4proto esp counter name esp_all
        ${perClass (
          c: ''oifname "eth1" meta l4proto esp meta priority ${c} counter name esp_${slug c}''
        )}
      }
    }
  '';

  node = baseline: ip: {
    imports = [ baseline ];
    virtualisation.vlans = [ 1 ];
    networking.enableIPv6 = false;
    # The test builds these devices itself; a DHCP client soliciting on them would race the test.
    networking.dhcpcd.denyInterfaces = [
      "cilium_host"
      "cilium_net"
      "vx0"
    ];
    networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
      {
        address = ip;
        prefixLength = 24;
      }
    ];
    environment.systemPackages = [
      pkgs.python3
      pkgs.iproute2
      pkgs.nftables
    ];
    boot.kernelModules = [
      "vxlan"
      "veth"
      "sch_ingress"
      "act_skbedit"
      "cls_flower"
      "cls_bpf"
    ];
  };
in
{
  name = "qos-forwarded-encap";
  behaviours = [ "QOS-7" ];
  requiresModules = [ "qos.nix" ];
  requiresOptions = [
    [
      "nixnet"
      "qos"
      "tunnels"
    ]
  ];
  test =
    { modules, baseline }:
    {
      name = "nixnet-qos-forwarded-encap";
      nodes = {
        a =
          { ... }:
          {
            imports = [
              (node baseline "192.168.1.1")
              modules.qos
            ];
            boot.kernel.sysctl = {
              "net.ipv4.ip_forward" = 1;
              "net.ipv4.conf.all.rp_filter" = 0;
              "net.ipv4.conf.default.rp_filter" = 0;
            };
            nixnet.qos = {
              enable = true;
              uplink = "eth1";
              rate = 100;
              dscp.stamp = false;
              slices.enable = false;
              tunnels.vx0.vxlanPort = vxlanPort;
            };
            # The control: the same machine without the declaration under test.
            specialisation.withoutVxlanPort.configuration = {
              nixnet.qos.tunnels.vx0.vxlanPort = lib.mkForce null;
            };
          };
        b =
          { ... }:
          {
            imports = [ (node baseline "192.168.1.2") ];
            systemd.services.echo = {
              wantedBy = [ "multi-user.target" ];
              serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${server}";
            };
          };
      };
      testScript = ''
        import json

        start_all()
        for m in (a, b):
            m.wait_for_unit("multi-user.target")
        b.wait_for_unit("echo.service")
        a.wait_for_unit("nixnet-qos-classify.service")
        a.wait_for_unit("nixnet-qos-eth1.service")
        a.succeed("systemctl stop nixnet-qos-reconcile.timer")
        print("QOSFWD kernel", a.succeed("uname -r").strip(), "ip_forward_update_priority at boot:", a.succeed("sysctl -n net.ipv4.ip_forward_update_priority").strip())

        for m, me, peer, idx in ((a, "192.168.1.1", "192.168.1.2", 1), (b, "192.168.1.2", "192.168.1.1", 2)):
            m.succeed(f"ip link add vx0 type vxlan id 10 local {me} remote {peer} dstport ${toString vxlanPort}")
            m.succeed(f"ip addr add 10.8.0.{idx}/24 dev vx0")
            m.succeed("ip link set vx0 mtu 1300 up")
            for src, dst, spi, rid, key in (("192.168.1.1", "192.168.1.2", "0x1001", 1, "${keyAB}"), ("192.168.1.2", "192.168.1.1", "0x1002", 2, "${keyBA}")):
                m.succeed(f"ip xfrm state add src {src} dst {dst} proto esp spi {spi} reqid {rid} mode tunnel aead 'rfc4106(gcm(aes))' {key} 128")
            # a encrypts only what the eBPF program marked, as Cilium's policy selects on its mark.
            mark = "mark 0x200 mask 0xff00" if idx == 1 else ""
            out_rid, in_rid = (1, 2) if idx == 1 else (2, 1)
            m.succeed(f"ip xfrm policy add src {me}/32 dst {peer}/32 proto udp dport ${toString vxlanPort} dir out {mark} tmpl src {me} dst {peer} proto esp reqid {out_rid} mode tunnel")
            m.succeed(f"ip xfrm policy add src {peer}/32 dst {me}/32 proto udp dport ${toString vxlanPort} dir in tmpl src {peer} dst {me} proto esp reqid {in_rid} mode tunnel")

        a.wait_for_unit("nixnet-qos-vx0.service")
        # Cilium's pair of devices. The program addresses frames to cilium_net's MAC and names its
        # ifindex; both are fixed here because the object is compiled before the machine exists.
        a.succeed("ip link add cilium_host index ${toString hostIfindex} address ${hostMac} type veth peer name cilium_net index ${toString netIfindex} address ${netMac}")
        a.succeed("ip link set cilium_host up && ip link set cilium_net up")
        # What the production node has on cilium_net (checked on the canary): no reverse-path
        # filter, and a source address that is local to this host is accepted.
        a.succeed("sysctl -w net.ipv4.conf.cilium_net.rp_filter=0 net.ipv4.conf.cilium_net.accept_local=1 net.ipv4.conf.cilium_host.rp_filter=0 net.ipv4.conf.eth1.rp_filter=0")
        a.succeed("tc qdisc add dev eth1 clsact")
        a.succeed("tc filter add dev eth1 egress prio 1 bpf direct-action obj ${redirectObj}/redirect.o section tc")
        assert "redirect.o" in a.succeed("tc filter show dev eth1 egress")
        a.succeed("nft -f ${observations}")
        # The first inner packets resolve the neighbour over the tunnel, through the redirect.
        a.wait_until_succeeds("ping -c1 -W2 10.8.0.2")
        for port in (5432, 6443, 9999):
            a.succeed(f"python3 ${probe} {port}")
        a.succeed("sleep 0.5")

        def counters():
            result = {}
            for item in json.loads(a.succeed("nft -j list counters table inet qos_observe"))["nftables"]:
                if "counter" in item:
                    c = item["counter"]
                    result[c["name"]] = c["packets"]
            for c in json.loads(a.succeed("tc -j -s class show dev eth1")):
                if c.get("class") == "htb" and c.get("handle") != "1:1":
                    result["htb_" + c["handle"].replace(":", "_")] = c["stats"]["packets"]
            return result

        def run(port, cls, sysctl):
            a.succeed(f"sysctl -w net.ipv4.ip_forward_update_priority={sysctl}")
            before = counters()
            a.succeed(f"python3 ${probe} {port}")
            a.succeed("sleep 0.5")
            d = {k: v - before[k] for k, v in counters().items()}
            print(f"QOSFWD port={port} class={cls} sysctl={sysctl}: {json.dumps(d, sort_keys=True)}")
            c = cls.replace(":", "_")
            # Hop 1: the label reaches the outer packet and the uplink's egress path intact.
            assert d["out_all"] > 0 and d["out_" + c] == d["out_all"], d
            # Hop 2: the redirect erases it, whatever the sysctl is. This is the kernel fact.
            assert d["redir_all"] == d["out_all"] and d["redir_zero"] == d["redir_all"], d
            assert d["fwd_in_zero"] == d["redir_all"], d
            # Hop 3: the packet is encrypted and leaves through the uplink.
            assert d["esp_all"] > 0, d
            return d, c

        # The default class also carries ambient traffic (neighbour discovery, DHCP), so the
        # uplink's own counters are compared with ">=" there and exactly everywhere else; the ESP
        # counters see nothing but the encrypted packets and are always exact.
        def lands_in(port, cls, sysctl):
            d, c = run(port, cls, sysctl)
            assert d["fwd_out_" + c] == d["redir_all"], d
            assert d["esp_" + c] == d["esp_all"], d
            assert d["htb_" + c] >= d["esp_all"], d
            for other in ("1_11", "1_12"):
                if other != c:
                    assert d["htb_" + other] == 0, d

        def lost(port, cls, sysctl):
            d, c = run(port, cls, sysctl)
            assert d["fwd_out_1_14"] == d["redir_all"], d
            assert d["esp_1_14"] == d["esp_all"] and d["esp_" + c] == 0, d
            assert d["htb_" + c] == 0 and d["htb_1_14"] >= d["esp_all"], d

        main = a.succeed("readlink -f /run/current-system").strip()
        for sysctl in (1, 0):
            with subtest(f"vxlanPort declared, ip_forward_update_priority={sysctl}: every inner class reaches its uplink class"):
                for port, cls in ((5432, "1:12"), (6443, "1:11"), (9999, "1:14")):
                    lands_in(port, cls, sysctl)

        with subtest("control: without vxlanPort the database and control classes are lost, at either sysctl value"):
            a.succeed(f"{main}/specialisation/withoutVxlanPort/bin/switch-to-configuration test")
            assert "@th," not in a.succeed("nft list chain inet nixnet-qos classify_fwd")
            for sysctl in (1, 0):
                for port, cls in ((5432, "1:12"), (6443, "1:11")):
                    lost(port, cls, sysctl)

        with subtest("switching back restores the classification"):
            a.succeed(f"{main}/bin/switch-to-configuration test")
            assert "@th," in a.succeed("nft list chain inet nixnet-qos classify_fwd")
            lands_in(5432, "1:12", 0)
      '';
    };
}
