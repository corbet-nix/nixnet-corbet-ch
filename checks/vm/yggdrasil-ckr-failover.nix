# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/vm/yggdrasil-ckr-failover.nix -- YGG-4.
#
# Two gateways in front of the same LAN. The daemon refuses one subnet under two keys (upstream ckr.rs `duplicate remote
# subnet`, turned into a panic in ipv6rwc.rs), has no config reload, and so has no automatic failover. This test documents
# the refusal, then measures the only fallback there is: the declared config changes (a NixOS specialisation stands in for
# the next deploy), the unit restarts, the LAN comes back through the other gateway. A TCP connection opened before is observed,
# not asserted. The fixture identities are disposable.
{ pkgs }:

let
  diag = import ./yggdrasil-ckr-diag.nix;
  ifn = "ygg"; # the mesh interface, set on every node below
  ng = pkgs.callPackage ../../pkgs/yggdrasil-ng/package.nix { };
  id = {
    gw1 = {
      private = "8ec9f3b00e682f9338ac7a3a58bf14611c23b05ecbb0879a72412713f252c8380b7250860b75c9705c16704ee30f13f9ecfe6b9d909068dee03677a0abc47438";
      public = "0b7250860b75c9705c16704ee30f13f9ecfe6b9d909068dee03677a0abc47438";
    };
    gw2 = {
      private = "08c7f6bf5a4b05ffdb2a3c04bdf270ab227db4e1b2703ed6fd0e78eb73e3d2c5fd1696da017bdcba47a3cab268ac20582f134f4a13872cdaff24dbb22cbe132e";
      public = "fd1696da017bdcba47a3cab268ac20582f134f4a13872cdaff24dbb22cbe132e";
    };
    client = {
      private = "20110fae744d12504329cef4006260ce798a53812598a6b86280b8ca0106c6e19e783395bf1f17fd26fd3e06c83c5bd26cf15c62b7a77abf7bcd05cd5816a26e";
      public = "9e783395bf1f17fd26fd3e06c83c5bd26cf15c62b7a77abf7bcd05cd5816a26e";
    };
  };

  identityUnit = key: {
    systemd.services.test-ygg-identity = {
      description = "Write a disposable Yggdrasil-ng test identity";
      wantedBy = [ "multi-user.target" ];
      before = [ "yggdrasil-ng.service" ];
      serviceConfig.Type = "oneshot";
      script = ''
        install -d -m 0700 /var/lib/yggdrasil-ng
        printf 'private_key = "%s"\n' '${key.private}' > /var/lib/yggdrasil-ng/identity.toml
        chmod 0600 /var/lib/yggdrasil-ng/identity.toml
      '';
    };
  };

  # vlan 1 carries the mesh links (client .1, gw1 .2, gw2 .3); vlan 2 is the LAN with fixed addresses
  uri = ip: key: "tcp://${ip}:5351?key=${key}&maxbackoff=5s";
  lan = "10.20.0.0/24";

  gateway = name: lanIp: meshIp: { ... }: {
    virtualisation.vlans = [ 1 2 ];
    environment.systemPackages = [ pkgs.socat pkgs.tcpdump ];
    networking.interfaces.eth2.ipv4.addresses = pkgs.lib.mkForce [ { address = lanIp; prefixLength = 24; } ];
    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
    # the baseline has the NixOS firewall off, so `networking.firewall.extraCommands` would never run: the nftables tables are declared directly
    networking.nftables.enable = true;
    networking.nftables.tables.ckr = {
      family = "ip";
      content = ''
        chain post {
          type nat hook postrouting priority srcnat; policy accept;
          ip saddr 10.99.0.0/24 oifname "eth2" counter masquerade
        }
      '';
    };
    nixnet.yggdrasilNg = {
      enable = true;
      package = ng;
      interface = ifn;
      listen = [ "tcp://${meshIp}:5351" ];
      allowedPublicKeys = [ id.client.public ];
      expectedPublicKey = id.${name}.public;
      ckr = {
        enable = true;
        addresses = [ "10.99.0.${if name == "gw1" then "1" else "4"}/24" ];
        remoteSubnets.${id.client.public} = [ "10.99.0.2/32" ];
      };
    };
  };
in
{
  name = "yggdrasil-ckr-failover";
  behaviours = [ "YGG-4" ];
  requiresModules = [ "yggdrasil-ng.nix" ];
  requiresOptions = [
    [ "nixnet" "yggdrasilNg" "enable" ]
    [ "nixnet" "yggdrasilNg" "ckr" "enable" ]
  ];

  test = { modules, baseline }: {
    name = "nixnet-yggdrasil-ckr-failover";
    nodes = {
      client = { lib, ... }: {
        imports = [ modules.yggdrasil-ng baseline (identityUnit id.client) ];
        virtualisation.vlans = [ 1 ];
        environment.systemPackages = [ pkgs.socat pkgs.tcpdump ];
        nixnet.yggdrasilNg = {
          enable = true;
          package = ng;
          interface = ifn;
          peers = [ (uri "192.168.1.2" id.gw1.public) (uri "192.168.1.3" id.gw2.public) ];
          allowedPublicKeys = [ id.gw1.public id.gw2.public ];
          expectedPublicKey = id.client.public;
          ckr = {
            enable = true;
            addresses = [ "10.99.0.2/24" ];
            remoteSubnets.${id.gw1.public} = [ lan ];
          };
        };
        # the declared config that changes: the same subnet under both keys, and the same subnet under gw2 only
        specialisation.dup.configuration.nixnet.yggdrasilNg.ckr.remoteSubnets =
          lib.mkForce { ${id.gw1.public} = [ lan ]; ${id.gw2.public} = [ lan ]; };
        specialisation.gw2.configuration.nixnet.yggdrasilNg.ckr.remoteSubnets =
          lib.mkForce { ${id.gw2.public} = [ lan ]; };
      };
      gw1 = { ... }: {
        imports = [ modules.yggdrasil-ng baseline (identityUnit id.gw1) (gateway "gw1" "10.20.0.1" "192.168.1.2") ];
      };
      gw2 = { ... }: {
        imports = [ modules.yggdrasil-ng baseline (identityUnit id.gw2) (gateway "gw2" "10.20.0.3" "192.168.1.3") ];
      };
      lan = { ... }: {
        imports = [ baseline ];
        virtualisation.vlans = [ 2 ];
        networking.interfaces.eth1.ipv4.addresses = pkgs.lib.mkForce [ { address = "10.20.0.2"; prefixLength = 24; } ];
        networking.firewall.enable = false;
        environment.systemPackages = [ pkgs.socat ];
      };
    };

    testScript = ''
      ${diag.testPrelude ifn}
      # transient units get no PATH of their own: every systemd-run below passes the shell's
      RUN = "systemd-run -E PATH=$PATH --unit="

      def masq(m):
          return nft_packets(m, "post", "masquerade")

      def now():
          return float(client.succeed("date +%s.%N").strip())

      def ping_log():
          # (timestamp, is_up) of the client's ping loop
          rows = [l.split() for l in client.succeed("cat /tmp/ping.log").splitlines() if l.strip()]
          return [(float(t), s == "up") for t, s in rows]

      def settle(label, keys):
          # after every configuration switch: the unit runs, the peering is up, one ping gets through; then say which config runs
          client.wait_until_succeeds("systemctl is-active yggdrasil-ng.service", timeout=60)
          wait_peers(client, keys, timeout=60)
          client.wait_until_succeeds("ping -c1 -W2 10.20.0.2", timeout=60)
          print("settled (%s): %s" % (label, client.succeed(
              "systemctl show -p MainPID -p ActiveEnterTimestamp yggdrasil-ng.service | tr '\\n' ' '; "
              "echo; sha256sum /run/yggdrasil-ng/node.toml | cut -c1-12; grep -A2 remote_subnets /run/yggdrasil-ng/node.toml").strip()))

      both = ["${id.gw1.public}", "${id.gw2.public}"]
      try:
          start_all()
          for m in (client, gw1, gw2, lan):
              m.wait_for_unit("multi-user.target", timeout=120)
          for m in (client, gw1, gw2):
              m.wait_for_unit("yggdrasil-ng.service", timeout=120)
          wait_peers(client, both)

          # 1. the subnet under gw1 only: gw1 carries it, gw2 sees nothing
          settle("base, gw1 only", ["${id.gw1.public}"])
          print("masquerade packets before: gw1=%d gw2=%d" % (masq(gw1), masq(gw2)))
          assert masq(gw1) > 0 and masq(gw2) == 0

          # 2. the same subnet under both keys: the daemon refuses it (no silent second route, no failover list)
          client.execute("/run/current-system/specialisation/dup/bin/switch-to-configuration test")
          client.wait_until_succeeds("journalctl -u yggdrasil-ng --no-pager | grep -q 'duplicate remote subnet'", timeout=60)
          print(client.execute("journalctl -u yggdrasil-ng --no-pager | grep -i -m3 'duplicate\\|CKR'")[1])
          client.fail("ping -c1 -W2 10.20.0.2")

          # 3. back to the one-gateway config, wait until it really runs; then a live connection, a ping loop, and gw1 dies
          client.succeed("/run/booted-system/bin/switch-to-configuration test")
          settle("back to base", ["${id.gw1.public}"])
          lan.succeed(RUN + "rx socat -u TCP4-LISTEN:7000,reuseaddr,fork OPEN:/tmp/rx.log,creat,append")
          lan.wait_until_succeeds("ss -ltn | grep -q ':7000'", timeout=30)
          client.succeed(RUN + "pingloop sh -c 'while :; do if ping -c1 -W1 10.20.0.2 >/dev/null 2>&1; then echo \"$(date +%s.%N) up\"; else echo \"$(date +%s.%N) down\"; fi; sleep 0.2; done >> /tmp/ping.log'")
          client.succeed(RUN + "tcpclient sh -c 'while :; do date +%s; sleep 1; done | socat -u - TCP:10.20.0.2:7000; echo exit=$? > /tmp/tcp.exit'")
          lan.wait_until_succeeds("test $(wc -l < /tmp/rx.log) -ge 3", timeout=60)

          t_stop = now()
          gw1.succeed("systemctl stop yggdrasil-ng.service")
          rx_at_stop = int(lan.succeed("wc -l < /tmp/rx.log").strip())
          # nothing else can carry the subnet: no automatic failover, so the loop stays down
          client.sleep(20)
          late_up = [t for t, up in ping_log() if up and t > t_stop + 10]
          print("answers 10..20 s after gw1 stopped, with gw2 up and the subnet declared on gw1 only: %d" % len(late_up))
          assert not late_up

          # 4. the declared config changes to gw2 (restart of the client's mesh unit): measure the gap
          t_switch = now()
          client.succeed("/run/current-system/specialisation/gw2/bin/switch-to-configuration test")
          client.wait_until_succeeds("awk -v t=%f '$1>t && $2==\"up\"' /tmp/ping.log | grep -q ." % t_switch, timeout=120)
          t_up = min(t for t, up in ping_log() if up and t > t_switch)
          print("MEASURED: LAN unreachable %.1f s after gw1 stopped, %.1f s after the switch started" % (t_up - t_stop, t_up - t_switch))
          assert t_up - t_switch < 90  # peer redial caps at 5 s (maxbackoff) plus session setup; 90 s is slack for slow CI nodes
          settle("gw2", ["${id.gw2.public}"])
          print("masquerade packets after: gw2=%d" % masq(gw2))
          assert masq(gw2) > 0

          # 5. the connection opened before: observed (the LAN host now sees gw2's address on the same 4-tuple), not asserted
          client.sleep(20)
          print("tcp client unit: %s" % client.execute("systemctl is-active tcpclient; cat /tmp/tcp.exit")[1].strip())
          print("lines at the LAN host: %d at gw1 stop, %d now" % (rx_at_stop, int(lan.succeed("wc -l < /tmp/rx.log").strip())))
          print(lan.succeed("ss -tn state all '( sport = :7000 )'"))
          # a new connection works through gw2
          client.succeed("echo fresh | socat -T3 - TCP:10.20.0.2:7000")
      except BaseException:
          diag(client, gw1, gw2)
          print(client.execute("cat /tmp/ping.log | tail -20; cat /tmp/tcp.exit; systemctl status tcpclient pingloop --no-pager")[1])
          print(lan.execute("ss -ltnp; systemctl status rx --no-pager; wc -l /tmp/rx.log")[1])
          raise
    '';
  };
}
