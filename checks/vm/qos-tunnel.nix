# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/vm/qos-tunnel.nix -- QOS-3.
#
# A critical flow and a bulk flow INSIDE one WireGuard tunnel, between a client running
# nixnet.qos and a server, across the bloated router of qos-common.nix. WireGuard hides the inner
# flow from the uplink (QOS-4 pins exactly what it clears), so three phases show what each layer
# buys:
#   baseline   nixnet.qos stopped
#   uplink     the uplink is shaped and classified, the tunnel device is not
#   tunnel     the tunnel device is shaped too, with the same classes on the inner packet
# A second critical flow runs on the node network (outside the tunnel) during every phase.
#
# Then the same again through a VXLAN device, which PRESERVES skb->priority (QOS-4): there the
# tunnel needs no queue of its own, only a label. `tunnels.vx0` has no rate, so the module installs
# flower filters that set the priority on the inner packet and the uplink queues the encapsulated
# packet by its inner class. The device is created after boot, which also proves the shaper unit
# follows a device that appears late.
{ pkgs }:

let
  c = import ./qos-common.nix { inherit pkgs; };

  # Disposable test keys, the same fixtures checks/vm/wireguard-transit.nix uses.
  keys = {
    client = {
      private = "yAOEtupYmQKUpxuQw2uuPVYN4AHbuiLFYbnoRGD/wl8=";
      public = "EAeLINHF0iu3LakRgQwNsBbwI3JPlorLpVqff8LDRjg=";
    };
    server = {
      private = "cG5a9C166gLQrPqDhBR4tji2EKxeX6mzHSw8PvNl/FY=";
      public = "tsV58S7om/cjbEz09+F0wJwq0Msyaq8CmE9iMunUlQY=";
    };
  };
in
{
  name = "qos-tunnel";
  behaviours = [ "QOS-3" ];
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
      name = "nixnet-qos-tunnel";

      nodes = {
        client =
          { ... }:
          {
            imports = [
              (c.clientBase baseline)
              modules.qos
            ];
            networking.wireguard.interfaces.wg0 = {
              ips = [ "10.9.0.1/24" ];
              privateKey = keys.client.private;
              listenPort = 51820;
              peers = [
                {
                  publicKey = keys.server.public;
                  allowedIPs = [ "10.9.0.2/32" ];
                  endpoint = "${c.addr.server}:51820";
                }
              ];
            };
            nixnet.qos = {
              enable = true;
              engine = "htb";
              uplink = "eth1";
              rate = c.providerRateMbit;
              # The tunnel's budget: the uplink's shaped rate minus WireGuard's framing.
              tunnels.wg0.rate = 17;
              tunnels.vx0 = { }; # label only
              classes.bulk.match = [
                {
                  protocol = "tcp";
                  dport = [ 5201 ];
                }
              ];
            };
          };
        router = { ... }: c.routerNode baseline;
        server =
          { ... }:
          {
            imports = [ (c.serverNode baseline) ];
            networking.wireguard.interfaces.wg0 = {
              ips = [ "10.9.0.2/24" ];
              privateKey = keys.server.private;
              listenPort = 51820;
              peers = [
                {
                  publicKey = keys.client.public;
                  allowedIPs = [ "10.9.0.1/32" ];
                }
              ];
            };
          };
      };

      testScript = ''
        ${c.helpers}

        start_all()
        for m in (client, router, server):
            m.wait_for_unit("multi-user.target")
        server.wait_for_unit("qos-echo.service")
        server.wait_for_unit("iperf3.service")
        provider()
        client.wait_for_unit("wireguard-wg0.service")
        server.wait_for_unit("wireguard-wg0.service")
        client.succeed("ping -c2 -W5 10.9.0.2")

        client.wait_for_unit("nixnet-qos-classify.service")
        client.wait_for_unit("nixnet-qos-eth1.service")
        client.wait_for_unit("nixnet-qos-wg0.service")
        client.succeed("tc qdisc show dev wg0 root | grep -q '^qdisc htb 1: '")
        client.succeed("tc filter show dev wg0 parent 1: | grep -q flower")

        # An already-present device emits no new event when a switch installs
        # its wants link. Reconciliation must start an inactive tunnel service.
        client.succeed("systemctl stop nixnet-qos-reconcile.timer")
        with subtest("reconciliation activates QoS on an existing tunnel"):
            client.succeed("systemctl stop nixnet-qos-wg0.service")
            client.fail("systemctl is-active --quiet nixnet-qos-wg0.service")
            client.succeed("systemctl start nixnet-qos-reconcile.service")
            client.wait_for_unit("nixnet-qos-wg0.service")
            client.succeed("tc qdisc show dev wg0 root | grep -q '^qdisc htb 1: '")
            client.fail("systemctl is-active --quiet nixnet-qos-vx0.service")

        def dual(label):
            return phase_dual(label, dst="10.9.0.2", inner_probe="10.9.0.2", outer_probe="${c.addr.server}")

        # BASELINE
        client.succeed("systemctl stop nixnet-qos-wg0.service nixnet-qos-eth1.service nixnet-qos-classify.service")
        base = dual("baseline")

        # UPLINK only
        client.succeed("systemctl start nixnet-qos-classify.service nixnet-qos-eth1.service")
        upl = dual("uplink")

        # TUNNEL too
        client.succeed("systemctl start nixnet-qos-wg0.service")
        tun = dual("tunnel")

        print(client.succeed("tc -s class show dev wg0"))
        print(client.succeed("tc -s class show dev eth1"))
        for k, v in (("baseline", base), ("uplink", upl), ("tunnel", tun)):
            print(f"QOSSUMMARY tunnel {k}: inner p99={v['inner']['p99']:.1f}ms outer p99={v['outer']['p99']:.1f}ms bulk={v['bulk_mbit']:.1f}Mbit")

        # ---- VXLAN: the class rides the preserved priority; the tunnel needs a label, not a queue.
        for m, me, peer, idx in (
            (client, "${c.addr.client}", "${c.addr.server}", 1),
            (server, "${c.addr.server}", "${c.addr.client}", 2),
        ):
            m.succeed(f"ip link add vx0 type vxlan id 10 local {me} remote {peer} dstport 4789")
            m.succeed(f"ip addr add 10.8.0.{idx}/24 dev vx0 && ip link set vx0 up")
        client.wait_for_unit("nixnet-qos-vx0.service")
        client.succeed("tc qdisc show dev vx0 root | grep -q '^qdisc prio 1: '")
        client.succeed("tc filter show dev vx0 parent 1: | grep -q flower")
        client.succeed("ping -c2 -W5 10.8.0.2")

        def class_packets(minor):
            lines = client.succeed("tc -s class show dev eth1").splitlines()
            for i, line in enumerate(lines):
                if line.startswith(f"class htb 1:{minor} "):
                    return int(lines[i + 1].split()[3])
            raise Exception(f"no class 1:{minor}")

        def vxlan(label):
            return phase_dual(label, dst="10.8.0.2", inner_probe="10.8.0.2", outer_probe="${c.addr.server}")

        client.succeed("systemctl stop nixnet-qos-wg0.service nixnet-qos-vx0.service nixnet-qos-eth1.service nixnet-qos-classify.service")
        vbase = vxlan("vxlan-baseline")
        client.succeed("systemctl start nixnet-qos-classify.service nixnet-qos-eth1.service")
        vupl = vxlan("vxlan-uplink")
        client.succeed("systemctl start nixnet-qos-vx0.service")
        before = class_packets(11)
        vlab = vxlan("vxlan-label")
        # The inner probe's packets reached the uplink already carrying the control class: the
        # uplink's control class counted them although no port rule names a VXLAN packet.
        assert class_packets(11) - before > 200, "the inner class did not reach the uplink"

        for k, v in (("baseline", vbase), ("uplink", vupl), ("label", vlab)):
            print(f"QOSSUMMARY vxlan {k}: inner p99={v['inner']['p99']:.1f}ms outer p99={v['outer']['p99']:.1f}ms bulk={v['bulk_mbit']:.1f}Mbit")

        for flow in ("inner", "outer"):
            assert vlab[flow]["p50"] * 5 < vbase[flow]["p50"], f"vxlan {flow} median not 5x better: {vbase} vs {vlab}"
            assert vlab[flow]["p99"] * 2 < vbase[flow]["p99"], f"vxlan {flow} p99 not 2x better: {vbase} vs {vlab}"
        assert vlab["bulk_mbit"] > 8, f"bulk was strangled: {vlab}"

        assert base["inner"]["p99"] > 100, f"baseline never bloated: {base}"
        # Relative to the baseline of the same run (see qos-htb-latency.nix for why).
        for flow in ("inner", "outer"):
            assert tun[flow]["p50"] * 5 < base[flow]["p50"], f"{flow} median not 5x better: {base} vs {tun}"
            assert tun[flow]["p99"] * 2 < base[flow]["p99"], f"{flow} p99 not 2x better: {base} vs {tun}"
        assert tun["bulk_mbit"] > 8, f"bulk was strangled: {tun}"
      '';
    };
}
