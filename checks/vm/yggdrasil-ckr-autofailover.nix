# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/vm/yggdrasil-ckr-autofailover.nix -- YGG-6.
#
# YGG-4 showed that the daemon has one gateway per subnet and no reload. Here the agent (cygg) on the client notices a dead gateway and
# moves the LAN to the other one by itself: probes every 2 s, 3 missed rounds, then a restart of the daemon with the other gateway in
# its configuration. Nothing in the test script moves the LAN; it only stops gw1 and measures. The fixture identities are disposable.
{ pkgs, cyggPackage }:

let
  diag = import ./yggdrasil-ckr-diag.nix;
  ifn = "ygg"; # the mesh interface, set on every node below
  ng = pkgs.callPackage ../../pkgs/yggdrasil-ng/package.nix { };
  cygg = if cyggPackage == null then throw "yggdrasil-ckr-autofailover: the cygg package is not wired in (packages.cygg of the nixnet flake)" else cyggPackage;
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

  uri = ip: key: "tcp://${ip}:5351?key=${key}&maxbackoff=5s";
  lan = "10.20.0.0/24";

  gateway = name: lanIp: meshIp: { ... }: {
    virtualisation.vlans = [ 1 2 ];
    environment.systemPackages = [ pkgs.socat pkgs.tcpdump ];
    networking.interfaces.eth2.ipv4.addresses = pkgs.lib.mkForce [ { address = lanIp; prefixLength = 24; } ];
    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
    # the baseline has the NixOS firewall off, so the nftables tables are declared directly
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
  name = "yggdrasil-ckr-autofailover";
  behaviours = [ "YGG-6" ];
  requiresModules = [ "yggdrasil-ng.nix" ];
  requiresOptions = [
    [ "nixnet" "yggdrasilNg" "enable" ]
    [ "nixnet" "yggdrasilNg" "ckr" "enable" ]
    [ "nixnet" "yggdrasilNg" "failover" "enable" ]
  ];

  test = { modules, baseline }: {
    name = "nixnet-yggdrasil-ckr-autofailover";
    nodes = {
      client = { ... }: {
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
          };
          failover = {
            enable = true;
            package = cygg;
            sites.lan = {
              subnets = [ lan ];
              gateways = [
                { name = "gw1"; key = id.gw1.public; }
                { name = "gw2"; key = id.gw2.public; }
              ];
            };
          };
        };
        # scenario 2: go back to the preferred gateway when it answers again (a shorter hold time keeps the test short)
        specialisation.returning.configuration.nixnet.yggdrasilNg.failover = {
          returnToPreferred = true;
          holdSecs = 10;
        };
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
      };
    };

    testScript = ''
      ${diag.testPrelude ifn}
      # transient units get no PATH of their own: every systemd-run below passes the shell's
      RUN = "systemd-run -E PATH=$PATH --unit="
      GW1 = "${id.gw1.public}"
      GW2 = "${id.gw2.public}"

      def masq(m):
          return nft_packets(m, "post", "masquerade")

      def now():
          return float(client.succeed("date +%s.%N").strip())

      def ping_log():
          rows = [l.split() for l in client.succeed("cat /tmp/ping.log").splitlines() if l.strip()]
          return [(float(t), s == "up") for t, s in rows]

      def switches():
          return int(client.execute("journalctl -u cygg --no-pager | grep -c 'cygg: switch'")[1].strip() or 0)

      def state_key():
          return json.loads(client.succeed("cat /var/lib/cygg/state.json"))["current"]["lan"]

      try:
          start_all()
          for m in (client, gw1, gw2, lan):
              m.wait_for_unit("multi-user.target", timeout=120)
          for m in (client, gw1, gw2):
              m.wait_for_unit("yggdrasil-ng.service", timeout=120)
          client.wait_for_unit("cygg.service", timeout=60)
          wait_peers(client, [GW1, GW2])
          client.wait_until_succeeds("ping -c1 -W2 10.20.0.2", timeout=60)
          # the daemon runs with the configuration the agent rendered: the LAN under gw1 only
          print(client.succeed("grep -A3 remote_subnets /run/yggdrasil-ng/node.toml"))
          assert masq(gw1) > 0 and masq(gw2) == 0

          # 1. gw1's daemon stops; nothing in this script moves the LAN
          client.succeed(RUN + "pingloop sh -c 'while :; do if ping -c1 -W1 10.20.0.2 >/dev/null 2>&1; then echo \"$(date +%s.%N) up\"; else echo \"$(date +%s.%N) down\"; fi; sleep 0.2; done >> /tmp/ping.log'")
          client.sleep(12)  # the agent's start-up grace is 10 s
          t_stop = now()
          gw1.succeed("systemctl stop yggdrasil-ng.service")
          first_down = first_up = None
          for _ in range(60):
              rows = ping_log()
              downs = [t for t, up in rows if not up and t > t_stop]
              if downs:
                  first_down = downs[0]
                  ups = [t for t, up in rows if up and t > first_down]
                  if ups:
                      first_up = ups[0]
                      break
              client.sleep(1)
          assert first_up is not None, "the LAN did not come back by itself within 60 s"
          print("MEASURED: automatic failover, LAN unreachable %.1f s (first failed ping to first answered ping; %.1f s after gw1 stopped)" % (first_up - first_down, first_up - t_stop))
          # detection: 3 rounds x 2 s (+1 s probe timeout), then the daemon restart (2 s) and the peering: about 10 s; 20 s leaves room for a slow CI node
          assert first_up - first_down < 20
          assert masq(gw2) > 0
          assert state_key() == GW2
          assert switches() == 1
          print(client.succeed("cat /var/lib/cygg/state.json"))
          dup = client.execute("journalctl -u yggdrasil-ng --no-pager | grep -c 'duplicate remote subnet'")[1].strip()
          print("daemon starts that refused a duplicate subnet: %s" % dup)
          assert dup == "0"

          # 2. gw1 comes back: by default the client stays on gw2, for longer than the hold time
          gw1.succeed("systemctl start yggdrasil-ng.service")
          wait_peers(client, [GW1, GW2])
          before = masq(gw1)
          client.sleep(40)
          assert switches() == 1 and state_key() == GW2
          assert masq(gw1) == before
          client.succeed("ping -c1 -W2 10.20.0.2")

          # 3. with return_to_preferred the client goes back to gw1 on its own
          client.succeed("/run/current-system/specialisation/returning/bin/switch-to-configuration test")
          client.wait_until_succeeds("systemctl is-active cygg.service", timeout=30)
          t_ret = now()
          client.wait_until_succeeds("journalctl -u cygg --no-pager | grep -q 'the preferred gateway answers again'", timeout=90)
          wait_peers(client, [GW1, GW2], timeout=60)
          client.wait_until_succeeds("ping -c1 -W2 10.20.0.2", timeout=60)
          print("MEASURED: return to the preferred gateway %.1f s after the agent restarted" % (now() - t_ret))
          assert state_key() == GW1
          assert masq(gw1) > before
          assert client.execute("journalctl -u yggdrasil-ng --no-pager | grep -c 'duplicate remote subnet'")[1].strip() == "0"
      except BaseException:
          diag(client, gw1, gw2)
          print(client.execute("journalctl -u cygg --no-pager | tail -30; cat /var/lib/cygg/state.json; grep -A3 remote_subnets /run/yggdrasil-ng/node.toml; systemctl status cygg cygg-apply.path --no-pager; tail -20 /tmp/ping.log")[1])
          capture(gw2, client, "10.20.0.2")
          raise
    '';
  };
}
