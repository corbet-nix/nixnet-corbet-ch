# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/vm/qos-common.nix -- the shared pieces of the nixnet.qos VM tests. Not a spec itself:
# checks/vm/default.nix lists only the files that return one.
#
# THE TOPOLOGY, and why it has three machines. Without a bottleneck there is nothing to prove: a
# virtual NIC has no rate, so a test that merely saturates it measures the host CPU. The
# bottleneck of the real fleet is the PROVIDER's per-VM rate limit, a deep drop-tail FIFO the node
# cannot see into. So the test models exactly that: a router whose egress is a deliberately
# bloated token-bucket (`tbf ... latency 400ms`), between a client that runs nixnet.qos and a
# server. The baseline phase runs the same load with nixnet.qos stopped; the QoS phase starts it.
# Same machines, same load, same router; the only difference is the module.
{ pkgs }:

let
  lib = pkgs.lib;
in
rec {
  providerRateMbit = 20;

  addr = {
    client = "192.168.1.1";
    clientGw = "192.168.1.2";
    serverGw = "192.168.2.2";
    server = "192.168.2.3";
    # The same topology in IPv6, so the rendered rules are proved on both families.
    client6 = "fd00:1::1";
    clientGw6 = "fd00:1::2";
    serverGw6 = "fd00:2::2";
    server6 = "fd00:2::3";
  };

  # A request/response loop that stands in for an etcd or Postgres commit: one byte out, one byte
  # back, 20 ms apart, over a connection that is already established. Prints percentiles as JSON.
  probe = pkgs.writeText "qos-probe.py" ''
    import json, socket, sys, time
    host, port, dur = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
    s = socket.create_connection((host, port), timeout=20)
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    lat = []
    end = time.monotonic() + dur
    while time.monotonic() < end:
        t = time.monotonic()
        s.sendall(b"x")
        s.recv(1)
        lat.append((time.monotonic() - t) * 1000.0)
        time.sleep(0.02)
    lat.sort()
    pct = lambda p: lat[min(len(lat) - 1, int(len(lat) * p / 100))]
    print(json.dumps({"n": len(lat), "p50": pct(50), "p90": pct(90), "p99": pct(99), "max": lat[-1]}))
  '';

  probeFile = probe;

  # Counters on the server for what ARRIVES: the DSCP the client's module stamped.
  serverCounters = pkgs.writeText "qos-server-counters.nft" ''
    table inet chk {
      counter v4_control_cs6 {}
      counter v6_control_cs6 {}
      counter v4_bulk_le {}
      counter icmp_default_class {}
      counter icmp_ef_leak {}
      chain in {
        type filter hook input priority 0; policy accept;
        ip dscp 0x30 tcp dport 2379 counter name v4_control_cs6
        ip6 dscp 0x30 tcp dport 2379 counter name v6_control_cs6
        ip dscp 0x01 tcp dport 5201 counter name v4_bulk_le
        ip protocol icmp ip dscp 0x00 counter name icmp_default_class
        ip protocol icmp ip dscp 0x2e counter name icmp_ef_leak
      }
    }
  '';

  echoServer = pkgs.writeText "qos-echo.py" ''
    import socket, threading
    def handle(c):
        c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        while True:
            d = c.recv(64)
            if not d:
                break
            c.sendall(d)
        c.close()
    s = socket.socket(socket.AF_INET6)
    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("::", 2379))
    s.listen(16)
    while True:
        c, _ = s.accept()
        threading.Thread(target=handle, args=(c,), daemon=True).start()
  '';

  # Machines shared by every test: a router that plays the provider, and a server.
  routerNode = baseline: {
    imports = [ baseline ];
    # One vCPU would make the probe compete with the bulk sender for the CPU, and that scheduling
    # delay would be reported as network latency.
    virtualisation.cores = 2;
    virtualisation.vlans = [
      1
      2
    ];
    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
    boot.kernel.sysctl."net.ipv6.conf.all.forwarding" = 1;
    networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
      {
        address = addr.clientGw;
        prefixLength = 24;
      }
    ];
    networking.interfaces.eth2.ipv4.addresses = lib.mkForce [
      {
        address = addr.serverGw;
        prefixLength = 24;
      }
    ];
    networking.interfaces.eth1.ipv6.addresses = [
      {
        address = addr.clientGw6;
        prefixLength = 64;
      }
    ];
    networking.interfaces.eth2.ipv6.addresses = [
      {
        address = addr.serverGw6;
        prefixLength = 64;
      }
    ];
  };

  serverNode = baseline: {
    imports = [ baseline ];
    # One vCPU would make the probe compete with the bulk sender for the CPU, and that scheduling
    # delay would be reported as network latency.
    virtualisation.cores = 2;
    virtualisation.vlans = [ 2 ];
    networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
      {
        address = addr.server;
        prefixLength = 24;
      }
    ];
    networking.interfaces.eth1.ipv4.routes = [
      {
        address = "192.168.1.0";
        prefixLength = 24;
        via = addr.serverGw;
      }
    ];
    networking.interfaces.eth1.ipv6.addresses = [
      {
        address = addr.server6;
        prefixLength = 64;
      }
    ];
    networking.interfaces.eth1.ipv6.routes = [
      {
        address = "fd00:1::";
        prefixLength = 64;
        via = addr.serverGw6;
      }
    ];
    environment.systemPackages = [
      pkgs.python3
      pkgs.iperf3
    ];
    services.iperf3 = {
      enable = true;
      port = 5201;
    };
    systemd.services.qos-echo = {
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${echoServer}";
    };
  };

  # The client's side of the topology, minus nixnet.qos.
  clientBase = baseline: {
    imports = [ baseline ];
    # One vCPU would make the probe compete with the bulk sender for the CPU, and that scheduling
    # delay would be reported as network latency.
    virtualisation.cores = 2;
    virtualisation.vlans = [ 1 ];
    networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
      {
        address = addr.client;
        prefixLength = 24;
      }
    ];
    networking.interfaces.eth1.ipv4.routes = [
      {
        address = "192.168.2.0";
        prefixLength = 24;
        via = addr.clientGw;
      }
    ];
    networking.interfaces.eth1.ipv6.addresses = [
      {
        address = addr.client6;
        prefixLength = 64;
      }
    ];
    networking.interfaces.eth1.ipv6.routes = [
      {
        address = "fd00:2::";
        prefixLength = 64;
        via = addr.clientGw6;
      }
    ];
    environment.systemPackages = [
      pkgs.python3
      pkgs.iperf3
      pkgs.jq
    ];
  };

  # The Python helpers every testScript starts with. `provider()` installs the bloated FIFO on
  # both router directions; `phase()` runs a bulk load, waits for the queue to fill, probes, and
  # returns the percentiles plus what the bulk flow achieved.
  helpers = ''
    import json


    def provider():
        for dev in ("eth1", "eth2"):
            router.succeed(
                f"tc qdisc replace dev {dev} root tbf rate ${toString providerRateMbit}mbit burst 32kbit latency 400ms"
            )


    def bulk_start(unit, slice_="", port=5201, dst="${addr.server}", secs=24):
        sl = f"--slice={slice_}" if slice_ else ""
        client.succeed(
            f"systemd-run --unit={unit} {sl} sh -c '${pkgs.iperf3}/bin/iperf3 -c {dst} -p {port} -t {secs} -P 2 --json > /tmp/{unit}.json'"
        )


    def bulk_mbit(unit):
        out = client.succeed(f"jq '.end.sum_received.bits_per_second // .end.sum_sent.bits_per_second' /tmp/{unit}.json")
        return float(out) / 1e6


    def probe(dst, port, secs=14):
        return json.loads(client.succeed(f"python3 ${probe} {dst} {port} {secs}"))


    def phase(label, dst="${addr.server}", probe_dst=None, slice_=""):
        bulk_start("bulk-load", slice_=slice_, dst=dst)
        client.sleep(6)
        res = probe(probe_dst or dst, 2379)
        client.wait_until_fails("systemctl is-active -q bulk-load.service", timeout=90)
        res["bulk_mbit"] = bulk_mbit("bulk-load")
        client.succeed("systemctl reset-failed bulk-load.service || true")
        print(f"QOSRESULT {label}: {json.dumps(res)}")
        return res


    def phase_dual(label, dst, inner_probe, outer_probe, slice_=""):
        # A second probe runs beside the first: one inside the tunnel, one on the node network.
        bulk_start("bulk-load", slice_=slice_, dst=dst)
        client.succeed(f"systemd-run --unit=probe2 sh -c '${pkgs.python3}/bin/python3 ${probe} {outer_probe} 2379 20 > /tmp/probe2.json'")
        client.sleep(6)
        res = {"inner": probe(inner_probe, 2379)}
        client.wait_until_fails("systemctl is-active -q probe2.service", timeout=60)
        res["outer"] = json.loads(client.succeed("cat /tmp/probe2.json"))
        client.wait_until_fails("systemctl is-active -q bulk-load.service", timeout=90)
        res["bulk_mbit"] = bulk_mbit("bulk-load")
        client.succeed("systemctl reset-failed bulk-load.service probe2.service || true")
        print(f"QOSRESULT {label}: {json.dumps(res)}")
        return res
  '';
}
