# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/vm/yggdrasil-ckr.nix -- YGG-3.
#
# Crypto-key routing end to end: a client reaches an IPv4 network behind a gateway node (the home-LAN-via-srv role) and an
# "internet" address through the same gateway (the exit-node role, the `inetv4` keyword), over a closed two-node mesh. The LAN host
# does not know the mesh and sees the gateway's address (masquerade). The fixture identities are disposable.
{ pkgs }:

let
  diag = import ./yggdrasil-ckr-diag.nix;
  ifn = "ygg"; # the mesh interface, set on every node below
  ng = pkgs.callPackage ../../pkgs/yggdrasil-ng/package.nix { };
  id = {
    gw = {
      private = "45a09a16239137d93c19ffd8cac6d04a9f5a1908297d2375f2cdb2aeaacf0217575667660e996e4d64127841baea4866c9b68913a1a27872a74d36d29ace8292";
      public = "575667660e996e4d64127841baea4866c9b68913a1a27872a74d36d29ace8292";
    };
    client = {
      private = "33bbb413d3837678be28946c352566ba4ab8c545e2c9cb317323b7330a3485d1219dae678a154d44de0765a18c4c4e692c0f5e9eb562ad41d9dbcc31b0825b76";
      public = "219dae678a154d44de0765a18c4c4e692c0f5e9eb562ad41d9dbcc31b0825b76";
    };
  };

  # the fixture identity, written before the mesh unit starts (it would otherwise generate a fresh key at its first start)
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

  # clients live on vlan 1 (client 192.168.1.1, gw 192.168.1.2); the LAN is vlan 2 with fixed addresses
  gwUri = "tcp://192.168.1.2:5351?key=${id.gw.public}&maxbackoff=5s";
  lan = "10.20.0.0/24";
  inet = "203.0.113.9";
in
{
  name = "yggdrasil-ckr";
  behaviours = [ "YGG-3" ];
  requiresModules = [ "yggdrasil-ng.nix" ];
  requiresOptions = [
    [ "nixnet" "yggdrasilNg" "enable" ]
    [ "nixnet" "yggdrasilNg" "ckr" "enable" ]
  ];

  test = { modules, baseline }: {
    name = "nixnet-yggdrasil-ckr";
    nodes = {
      client = { ... }: {
        imports = [ modules.yggdrasil-ng baseline (identityUnit id.client) ];
        virtualisation.vlans = [ 1 ];
        environment.systemPackages = [ pkgs.socat pkgs.tcpdump ];
        nixnet.yggdrasilNg = {
          enable = true;
          package = ng;
          interface = ifn;
          peers = [ gwUri ];
          allowedPublicKeys = [ id.gw.public ];
          expectedPublicKey = id.client.public;
          ckr = {
            enable = true;
            addresses = [ "10.99.0.2/24" ];
            remoteSubnets.${id.gw.public} = [ lan "inetv4" ];
          };
        };
      };
      gw = { ... }: {
        imports = [ modules.yggdrasil-ng baseline (identityUnit id.gw) ];
        virtualisation.vlans = [ 1 2 ];
        environment.systemPackages = [ pkgs.socat pkgs.tcpdump ];
        networking.interfaces.eth2.ipv4.addresses = pkgs.lib.mkForce [ { address = "10.20.0.1"; prefixLength = 24; } ];
        boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
        # the "internet" address lives on the LAN host's eth1; without this route the gateway would send it to its default route
        # (the QEMU user network), where nothing answers, and the masquerade rule (oifname eth2) would never match
        networking.interfaces.eth2.ipv4.routes = [ { address = inet; prefixLength = 32; via = "10.20.0.2"; } ];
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
          listen = [ "tcp://192.168.1.2:5351" ];
          allowedPublicKeys = [ id.client.public ];
          expectedPublicKey = id.gw.public;
          ckr = {
            enable = true;
            addresses = [ "10.99.0.1/24" ];
            remoteSubnets.${id.client.public} = [ "10.99.0.2/32" ];
          };
        };
      };
      lan = { ... }: {
        imports = [ baseline ];
        virtualisation.vlans = [ 2 ];
        networking.interfaces.eth1.ipv4.addresses = pkgs.lib.mkForce [
          { address = "10.20.0.2"; prefixLength = 24; }
          { address = inet; prefixLength = 32; }
        ];
        networking.firewall.enable = false;
      };
    };

    testScript = ''
      ${diag.testPrelude ifn}
      try:
          start_all()
          for m in (client, gw, lan):
              m.wait_for_unit("multi-user.target", timeout=120)
          client.wait_for_unit("yggdrasil-ng.service", timeout=120)
          gw.wait_for_unit("yggdrasil-ng.service", timeout=120)
          wait_peers(client, ["${id.gw.public}"])

          # the home-LAN role: an IPv4 network behind the gateway, which the LAN host sees as the gateway's own address
          client.wait_until_succeeds("ping -c1 -W2 10.20.0.2", timeout=60)
          # the exit-node role: an address in the `inetv4` ranges, outside the LAN
          client.succeed("ping -c1 -W2 ${inet}")
      except BaseException:
          diag(client, gw)
          capture(gw, client, "10.20.0.2")
          capture(gw, client, "${inet}")
          print(gw.execute("ip route get ${inet}")[1])
          raise

      # the LAN host does not know the mesh: it cannot reach the client's tunnel address (nothing routes it)
      lan.fail("ping -c1 -W2 10.99.0.2")
      # and the mesh peering itself (192.168.1.0/24) never went through the tunnel
      client.succeed("ip route get 192.168.1.2 | grep -q eth1")
    '';
  };
}
