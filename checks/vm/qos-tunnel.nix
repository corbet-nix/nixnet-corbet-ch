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

        assert base["inner"]["p99"] > 100, f"baseline never bloated: {base}"
        # Relative to the baseline of the same run (see qos-htb-latency.nix for why).
        for flow in ("inner", "outer"):
            assert tun[flow]["p50"] * 5 < base[flow]["p50"], f"{flow} median not 5x better: {base} vs {tun}"
            assert tun[flow]["p99"] * 2 < base[flow]["p99"], f"{flow} p99 not 2x better: {base} vs {tun}"
        assert tun["bulk_mbit"] > 8, f"bulk was strangled: {tun}"
      '';
    };
}
