# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/vm/qos-htb-latency.nix -- QOS-1.
#
# A small request/response flow on an etcd port keeps its latency while bulk traffic saturates
# the uplink, with the HTB engine. See qos-common.nix for why the topology has a router.
{ pkgs }:

let
  c = import ./qos-common.nix { inherit pkgs; };
in
{
  name = "qos-htb-latency";
  behaviours = [ "QOS-1" ];
  requiresModules = [ "qos.nix" ];
  requiresOptions = [
    [
      "nixnet"
      "qos"
      "enable"
    ]
    [
      "nixnet"
      "qos"
      "rate"
    ]
    [
      "nixnet"
      "qos"
      "classes"
    ]
  ];

  test =
    { modules, baseline }:
    {
      name = "nixnet-qos-htb-latency";

      nodes = {
        client =
          { ... }:
          {
            imports = [
              (c.clientBase baseline)
              modules.qos
            ];
            nixnet.qos = {
              enable = true;
              engine = "htb";
              uplink = "eth1";
              rate = c.providerRateMbit;
              # Bulk is found by port here; qos-cake-latency finds it by cgroup slice.
              classes.bulk.match = [
                {
                  protocol = "tcp";
                  dport = [ 5201 ];
                }
              ];
            };
          };
        router = { ... }: c.routerNode baseline;
        server = { ... }: c.serverNode baseline;
      };

      testScript = ''
        ${c.helpers}

        start_all()
        for m in (client, router, server):
            m.wait_for_unit("multi-user.target")
        server.wait_for_unit("qos-echo.service")
        server.wait_for_unit("iperf3.service")
        provider()
        client.succeed("ping -c1 -W5 ${c.addr.server}")
        server.succeed("nft -f ${c.serverCounters}")

        # The module is up from boot, and says what it did.
        client.wait_for_unit("nixnet-qos-classify.service")
        client.wait_for_unit("nixnet-qos-eth1.service")
        client.succeed("tc qdisc show dev eth1 root | grep -q '^qdisc htb 1: '")
        client.succeed("nft list chain inet nixnet-qos output | grep -q 'oifname != \"eth1\" return'")

        # A table nixnet.qos does not own must survive its whole life cycle (FW-2's rule, kept).
        client.succeed("nft add table inet foreign-test && nft add chain inet foreign-test keep")

        # BASELINE: same machines, same load, same router -- nixnet.qos stopped.
        client.succeed("systemctl stop nixnet-qos-reconcile.timer nixnet-qos-eth1.service nixnet-qos-classify.service")
        client.fail("tc qdisc show dev eth1 root | grep -q htb")
        client.fail("nft list table inet nixnet-qos")
        base = phase("baseline")

        # QOS: start it again; the foreign table is still there.
        client.succeed("systemctl start nixnet-qos-classify.service nixnet-qos-eth1.service")
        client.succeed("nft list table inet foreign-test")
        qos = phase("htb")

        # DSCP on the wire, both families, and the rule that nothing promotes itself: the server
        # counts what ARRIVED. (The counters are installed before the traffic, below.)
        def counter(name):
            for item in json.loads(server.succeed("nft -j list counters table inet chk"))["nftables"]:
                c = item.get("counter")
                if c and c["name"] == name:
                    return c["packets"]
            raise Exception(f"no counter {name}")

        default_before = counter("icmp_default_class")
        client.succeed("python3 ${c.probeFile} ${c.addr.server6} 2379 3")
        client.succeed("python3 ${c.probeFile} ${c.addr.server} 2379 3")
        client.succeed("ping -c3 -W3 -Q 0xb8 ${c.addr.server}")  # an app asking for EF

        for name, why in (
            ("v4_control_cs6", "IPv4 control stamped CS6"),
            ("v6_control_cs6", "IPv6 control stamped CS6"),
            ("v4_bulk_le", "bulk stamped LE"),
        ):
            assert counter(name) > 0, f"no packet arrived matching: {why}"
        assert counter("icmp_default_class") - default_before >= 3, "an app's EF request was not reset to the default class"
        assert counter("icmp_ef_leak") == 0, "an application promoted itself to EF"

        print(client.succeed("tc -s class show dev eth1"))
        print(client.succeed("nft list chain inet nixnet-qos classify_out"))
        print(client.succeed("tc -s qdisc show dev eth1"))
        print(f"QOSSUMMARY htb p99 baseline={base['p99']:.1f}ms qos={qos['p99']:.1f}ms ratio={base['p99']/qos['p99']:.1f}x")

        assert base["p99"] > 100, f"baseline never bloated; the test proves nothing: {base}"
        # Thresholds are RELATIVE to the baseline measured in the same run: these VMs share a
        # busy build host, so an absolute tail is a statement about the host, not the module.
        assert qos["p50"] * 5 < base["p50"], f"median not 5x better: {base} vs {qos}"
        assert qos["p90"] * 3 < base["p90"], f"p90 not 3x better: {base} vs {qos}"
        assert qos["p99"] * 2 < base["p99"], f"p99 not 2x better: {base} vs {qos}"
        assert qos["bulk_mbit"] > 10, f"bulk was strangled instead of shaped: {qos}"
      '';
    };
}
