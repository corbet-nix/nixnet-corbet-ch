# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/vm/yggdrasil-ckr-source-binding.nix -- YGG-5.
#
# Is the inner IPv4 source address of a tunnelled packet bound to the sender's key? A gateway forwards without masquerade, so
# the LAN host sees the real per-device mesh address. Upstream ckr.rs/ipv6rwc.rs (ckr_read_validate) looks the inner source up in
# the remote-subnet table and drops the packet unless the entry belongs to the sending key; this test shows the result.
# The fixture identities are disposable.
{ pkgs }:

let
  diag = import ./yggdrasil-ckr-diag.nix;
  ifn = "ygg"; # the mesh interface, set on every node below
  ng = pkgs.callPackage ../../pkgs/yggdrasil-ng/package.nix { };
  id = {
    gw = {
      private = "817f1812db4448e18cae8a21e229d8e42b1fbc27038736c53667ed045157f7265ff6e6ee57fbc3574f2a915e47d3c6a499989997d57742021db310013a8570db";
      public = "5ff6e6ee57fbc3574f2a915e47d3c6a499989997d57742021db310013a8570db";
    };
    a = {
      private = "44427369713ac855cc4c55d3986918f2c8d7c10b4e219961b45d29394c9458cc1377f1b5f7710e45fe013c7b5ce17c4c178d04ff698e6e00117596a7b8370481";
      public = "1377f1b5f7710e45fe013c7b5ce17c4c178d04ff698e6e00117596a7b8370481";
    };
    b = {
      private = "d7a564235c19e3deb353703bf1e0edc6be96e21b20507cdc6b7b795ed7c9abbe5e000e625023725b7c6290cc5ada1b1f064c6846c10bce550176acffd82d8600";
      public = "5e000e625023725b7c6290cc5ada1b1f064c6846c10bce550176acffd82d8600";
    };
    c = {
      private = "fff13e05de89b30c1a4c18a48e31336b784789687fa7a4247af84a4148918230e9c29615722f8faf9b47d8864353f9c69a7250152b2ecafddf43d3350b4ccd1f";
      public = "e9c29615722f8faf9b47d8864353f9c69a7250152b2ecafddf43d3350b4ccd1f";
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

  gwUri = "tcp://192.168.1.4:5351?key=${id.gw.public}&maxbackoff=5s";
  lan = "10.20.0.0/24";

  # clients a, b, c are 192.168.1.1-3 on vlan 1; the gateway is .4
  client = name: addr: { ... }: {
    virtualisation.vlans = [ 1 ];
    environment.systemPackages = [ pkgs.socat pkgs.tcpdump ];
    # the baseline has the NixOS firewall off: counters are nftables rules. The one that counts echo requests with source .2 leaving by the tunnel
    networking.nftables.enable = true;
    networking.nftables.tables.ckr = {
      family = "ip";
      content = ''
        chain out {
          type filter hook output priority filter; policy accept;
          oifname "${ifn}" ip saddr 10.99.0.2 icmp type echo-request counter
        }
      '';
    };
    nixnet.yggdrasilNg = {
      enable = true;
      package = ng;
      interface = ifn;
      peers = [ gwUri ];
      allowedPublicKeys = [ id.gw.public ];
      expectedPublicKey = id.${name}.public;
      ckr = {
        enable = true;
        addresses = [ "${addr}/24" ];
        remoteSubnets.${id.gw.public} = [ lan ];
      };
    };
  };
in
{
  name = "yggdrasil-ckr-source-binding";
  behaviours = [ "YGG-5" ];
  requiresModules = [ "yggdrasil-ng.nix" ];
  requiresOptions = [
    [ "nixnet" "yggdrasilNg" "enable" ]
    [ "nixnet" "yggdrasilNg" "ckr" "enable" ]
  ];

  test = { modules, baseline }: {
    name = "nixnet-yggdrasil-ckr-source-binding";
    nodes = {
      clienta = { ... }: { imports = [ modules.yggdrasil-ng baseline (identityUnit id.a) (client "a" "10.99.0.2") ]; };
      clientb = { ... }: { imports = [ modules.yggdrasil-ng baseline (identityUnit id.b) (client "b" "10.99.0.3") ]; };
      clientc = { ... }: { imports = [ modules.yggdrasil-ng baseline (identityUnit id.c) (client "c" "10.99.0.4") ]; };
      gw = { ... }: {
        imports = [ modules.yggdrasil-ng baseline (identityUnit id.gw) ];
        virtualisation.vlans = [ 1 2 ];
            networking.interfaces.eth2.ipv4.addresses = pkgs.lib.mkForce [ { address = "10.20.0.1"; prefixLength = 24; } ];
        boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
        # no masquerade: the LAN host sees the mesh address. The baseline has the NixOS firewall off, so the counters per
        # source are nftables rules (the daemon's drop shows as a counter that stays at 0).
        environment.systemPackages = [ pkgs.socat pkgs.tcpdump ];
        networking.nftables.enable = true;
        networking.nftables.tables.ckr = {
          family = "ip";
          content = ''
            chain ckrforward {
              type filter hook forward priority filter; policy accept;
              iifname "${ifn}" oifname "eth2" ip saddr 10.99.0.2 counter
              iifname "${ifn}" oifname "eth2" ip saddr 10.99.0.3 counter
              iifname "${ifn}" oifname "eth2" ip saddr 10.99.0.4 counter
            }
          '';
        };
        nixnet.yggdrasilNg = {
          enable = true;
          package = ng;
          interface = ifn;
          listen = [ "tcp://192.168.1.4:5351" ];
          # c is an allowed peer, but has no remote subnet entry
          allowedPublicKeys = [ id.a.public id.b.public id.c.public ];
          expectedPublicKey = id.gw.public;
          ckr = {
            enable = true;
            addresses = [ "10.99.0.1/24" ];
            remoteSubnets = { ${id.a.public} = [ "10.99.0.2/32" ]; ${id.b.public} = [ "10.99.0.3/32" ]; };
          };
        };
      };
      lan = { ... }: {
        imports = [ baseline ];
        virtualisation.vlans = [ 2 ];
        networking.interfaces.eth1.ipv4.addresses = pkgs.lib.mkForce [ { address = "10.20.0.2"; prefixLength = 24; } ];
        networking.interfaces.eth1.ipv4.routes = [ { address = "10.99.0.0"; prefixLength = 24; via = "10.20.0.1"; } ];
        networking.firewall.enable = false;
        environment.systemPackages = [ pkgs.socat pkgs.tcpdump ];
      };
    };

    testScript = ''
      ${diag.testPrelude ifn}
      def fwd(src):
          # packets the gateway's forward chain saw from this inner source
          return nft_packets(gw, "ckrforward", "ip saddr %s " % src)

      import shlex
      # transient units get no PATH of their own: every systemd-run below passes the shell's
      RUN = "systemd-run -E PATH=$PATH --unit="

      try:
          start_all()
          for m in (clienta, clientb, clientc, gw, lan):
              m.wait_for_unit("multi-user.target", timeout=120)
          for m in (clienta, clientb, clientc, gw):
              m.wait_for_unit("yggdrasil-ng.service", timeout=120)
          wait_peers(gw, ["${id.a.public}", "${id.b.public}", "${id.c.public}"])
          inner = "socat TCP4-LISTEN:7000,reuseaddr,fork SYSTEM:'echo $SOCAT_PEERADDR >> /tmp/peers'"
          lan.succeed(RUN + "peers sh -c " + shlex.quote(inner))
          lan.wait_until_succeeds("ss -ltn | grep -q ':7000'", timeout=30)

          # a. the LAN host sees each device by its own mesh address
          for m in (clienta, clientb):
              m.wait_until_succeeds("ping -c1 -W2 10.20.0.2", timeout=120)
              m.succeed("echo hello | socat -T2 - TCP:10.20.0.2:7000")
          lan.wait_until_succeeds("test $(sort -u /tmp/peers | wc -l) -eq 2", timeout=30)
          peers = lan.succeed("sort -u /tmp/peers").split()
          print("the LAN host saw: %s" % peers)
          assert peers == ["10.99.0.2", "10.99.0.3"]

          # b. clientb claims clientA's address: it leaves clientb through the tunnel interface, the gateway daemon drops it
          clientb.succeed("ip link add spoof0 type dummy && ip addr add 10.99.0.2/32 dev spoof0 && ip link set spoof0 up")
          f0 = fwd("10.99.0.2")
          lan.succeed(RUN + "cap sh -c 'tcpdump -ni eth1 -c 1 icmp and src 10.99.0.2 > /tmp/cap 2>&1'")
          clientb.execute("ping -I 10.99.0.2 -c3 -W1 10.20.0.2")
          sent = nft_packets(clientb, "out", "ip saddr 10.99.0.2 ")
          print("spoofed packets sent by clientb into ${ifn}: %d; the gateway forwarded %d of them" % (sent, fwd("10.99.0.2") - f0))
          print(gw.succeed("nft list chain ip ckr ckrforward"))
          print("capture on the LAN host for src 10.99.0.2 (empty = nothing arrived): %s" % lan.succeed("cat /tmp/cap"))
          assert sent >= 3
          assert fwd("10.99.0.2") == f0   # bound to the key: dropped by the daemon before the kernel sees it
          # control: the same address from its real owner is forwarded
          clienta.succeed("ping -c1 -W2 10.20.0.2")
          assert fwd("10.99.0.2") > f0

          # c. an allowed peer without a remote subnet entry on the gateway is dropped on the inner source
          clientc.fail("ping -c3 -W1 10.20.0.2")
          print("forwarded for clientc (10.99.0.4): %d" % fwd("10.99.0.4"))
          assert fwd("10.99.0.4") == 0

          # d. clientA reaches clientB's mesh address only if somebody routes it: nobody does
          clienta.fail("ping -c3 -W1 10.99.0.3")
          print(gw.execute("journalctl -u yggdrasil-ng --no-pager | tail -5")[1])
      except BaseException:
          diag(clienta, clientb, clientc, gw)
          print(lan.execute("ss -ltnp; systemctl status peers --no-pager; cat /tmp/peers")[1])
          raise
    '';
  };
}
