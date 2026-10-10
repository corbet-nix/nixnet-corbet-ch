# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/vm/qos-cake-latency.nix -- QOS-2 and QOS-6.
#
# The CAKE engine, with the bulk transfer found by cgroup slice instead of by port, and the drift
# repair: a root qdisc replaced by something else, a table deleted by hand.
{ pkgs }:

let
  c = import ./qos-common.nix { inherit pkgs; };
in
{
  name = "qos-cake-latency";
  behaviours = [
    "QOS-2"
    "QOS-6"
  ];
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
      "engine"
    ]
    [
      "nixnet"
      "qos"
      "reconcile"
      "interval"
    ]
  ];

  test =
    { modules, baseline }:
    {
      name = "nixnet-qos-cake-latency";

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
              engine = "cake";
              uplink = "eth1";
              rate = c.providerRateMbit;
              reconcile.interval = "5s";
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

        client.wait_for_unit("nixnet-qos-classify.service")
        client.wait_for_unit("nixnet-qos-eth1.service")
        client.succeed("tc qdisc show dev eth1 root | grep -q '^qdisc cake 1: '")

        # BASELINE, nixnet.qos stopped.
        client.succeed("systemctl stop nixnet-qos-reconcile.timer nixnet-qos-eth1.service nixnet-qos-classify.service")
        client.fail("tc qdisc show dev eth1 root | grep -q cake")
        base = phase("baseline", slice_="nixnet-qos-bulk.slice")

        # QOS, the bulk transfer sits in the bulk slice and no port rule names it.
        client.succeed("systemctl start nixnet-qos-classify.service nixnet-qos-eth1.service")
        qos = phase("cake", slice_="nixnet-qos-bulk.slice")

        print(client.succeed("tc -s qdisc show dev eth1"))
        print(client.succeed("nft list chain inet nixnet-qos classify_out"))
        print(f"QOSSUMMARY cake p99 baseline={base['p99']:.1f}ms qos={qos['p99']:.1f}ms ratio={base['p99']/qos['p99']:.1f}x")

        assert base["p99"] > 100, f"baseline never bloated; the test proves nothing: {base}"
        # Thresholds are RELATIVE to the baseline measured in the same run: these VMs share a
        # busy build host, so an absolute tail is a statement about the host, not the module.
        assert qos["p50"] * 5 < base["p50"], f"median not 5x better: {base} vs {qos}"
        assert qos["p90"] * 3 < base["p90"], f"p90 not 3x better: {base} vs {qos}"
        assert qos["p99"] * 2 < base["p99"], f"p99 not 2x better: {base} vs {qos}"
        assert qos["bulk_mbit"] > 10, f"bulk was strangled instead of shaped: {qos}"

        # QOS-6: something else takes the root qdisc; the module notices and takes it back.
        client.succeed("systemctl start nixnet-qos-reconcile.timer")
        client.succeed("tc qdisc replace dev eth1 root fq")
        client.fail("tc qdisc show dev eth1 root | grep -q '^qdisc cake 1: '")
        client.wait_until_succeeds("tc qdisc show dev eth1 root | grep -q '^qdisc cake 1: '", timeout=90)
        # ... and a hand-deleted table comes back.
        client.succeed("nft delete table inet nixnet-qos")
        client.wait_until_succeeds("nft list table inet nixnet-qos", timeout=90)
        client.succeed("journalctl -t nixnet-qos | grep -q 'no longer ours'")
        # Maintenance pauses reconciliation before stopping the device service.
        client.succeed("systemctl stop nixnet-qos-reconcile.timer nixnet-qos-eth1.service")
        client.sleep(15)
        client.fail("tc qdisc show dev eth1 root | grep -q '^qdisc cake'")
      '';
    };
}
