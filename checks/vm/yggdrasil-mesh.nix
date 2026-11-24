# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/vm/yggdrasil-mesh.nix -- YGG-1, YGG-2.
#
# Three real kernels prove the shape of a closed Yggdrasil-ng mesh: a hub that listens and allows exactly one key, a client that
# dials it with the key pinned, and a stranger whose key the hub does not list. The identities are DISPOSABLE test fixtures
# (the module reads only the `private_key` line of identity.toml, so a fixture is that one line, written before the unit starts).
{ pkgs }:

let
  ng = pkgs.callPackage ../../pkgs/yggdrasil-ng/package.nix { };
  id = {
    hub = {
      private = "45a09a16239137d93c19ffd8cac6d04a9f5a1908297d2375f2cdb2aeaacf0217575667660e996e4d64127841baea4866c9b68913a1a27872a74d36d29ace8292";
      public = "575667660e996e4d64127841baea4866c9b68913a1a27872a74d36d29ace8292";
    };
    client = {
      private = "33bbb413d3837678be28946c352566ba4ab8c545e2c9cb317323b7330a3485d1219dae678a154d44de0765a18c4c4e692c0f5e9eb562ad41d9dbcc31b0825b76";
      public = "219dae678a154d44de0765a18c4c4e692c0f5e9eb562ad41d9dbcc31b0825b76";
    };
    stranger = {
      private = "3188983e2ee3547b6238fc9e6aa8d2d2374ce26fd8b6bea50d25eefc2999b749af263280a33fb7cddc4b429aacd064add079bc5e1211549fb22ab187a1a2602a";
      public = "af263280a33fb7cddc4b429aacd064add079bc5e1211549fb22ab187a1a2602a";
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

  hubUri = "tcp://192.168.1.1:5351?key=${id.hub.public}&maxbackoff=5s";
in
{
  name = "yggdrasil-mesh";
  behaviours = [
    "YGG-1"
    "YGG-2"
  ];
  requiresModules = [ "yggdrasil-ng.nix" ];
  requiresOptions = [
    [ "nixnet" "yggdrasilNg" "enable" ]
    [ "nixnet" "yggdrasilNg" "allowedPublicKeys" ]
    [ "nixnet" "yggdrasilNg" "expectedPublicKey" ]
  ];

  test = { modules, baseline }: {
    name = "nixnet-yggdrasil-mesh";

    nodes = {
      hub = { ... }: {
        imports = [ modules.yggdrasil-ng baseline (identityUnit id.hub) ];
        environment.systemPackages = [ pkgs.netcat-openbsd ];
        virtualisation.vlans = [ 1 ];
        networking.interfaces.eth1.ipv4.addresses = [ { address = "192.168.1.1"; prefixLength = 24; } ];
        networking.firewall.allowedTCPPorts = [ 5351 ];
        nixnet.yggdrasilNg = {
          enable = true;
          package = ng;
          listen = [ "tcp://192.168.1.1:5351" ];
          allowedPublicKeys = [ id.client.public ];
          expectedPublicKey = id.hub.public;
          keyBelow = 65536;
        };
      };
      client = { ... }: {
        imports = [ modules.yggdrasil-ng baseline (identityUnit id.client) ];
        environment.systemPackages = [ pkgs.netcat-openbsd ];
        virtualisation.vlans = [ 1 ];
        networking.interfaces.eth1.ipv4.addresses = [ { address = "192.168.1.2"; prefixLength = 24; } ];
        nixnet.yggdrasilNg = {
          enable = true;
          package = ng;
          peers = [ hubUri ];
          allowedPublicKeys = [ id.hub.public ];
          expectedPublicKey = id.client.public;
        };
      };
      stranger = { ... }: {
        imports = [ modules.yggdrasil-ng baseline (identityUnit id.stranger) ];
        environment.systemPackages = [ pkgs.netcat-openbsd ];
        virtualisation.vlans = [ 1 ];
        networking.interfaces.eth1.ipv4.addresses = [ { address = "192.168.1.3"; prefixLength = 24; } ];
        nixnet.yggdrasilNg = {
          enable = true;
          package = ng;
          peers = [ hubUri ];
          allowedPublicKeys = [ id.hub.public ];
          expectedPublicKey = id.stranger.public;
        };
      };
    };

    testScript = ''
      start_all()
      for m in (hub, client, stranger):
          m.wait_for_unit("yggdrasil-ng.service")
          m.wait_until_succeeds("test -s /var/lib/yggdrasil-ng/public")

      # the published key is the declared one, the address is the one the key derives
      hub.succeed("grep -q '^public_key = ${id.hub.public}$' /var/lib/yggdrasil-ng/public")
      client.succeed("grep -q '^public_key = ${id.client.public}$' /var/lib/yggdrasil-ng/public")
      hub_addr = hub.succeed("sed -n 's/^address = //p' /var/lib/yggdrasil-ng/public").strip()

      peers_cmd = "echo '{\"request\":\"getPeers\"}' | nc -U -N /run/yggdrasil-ng/admin.sock"

      # YGG-1: the allowed, pinned client has a session on the hub, and reaches the hub's mesh address
      try:
          hub.wait_until_succeeds(peers_cmd + " | grep -q ${id.client.public}", timeout=120)
          client.wait_until_succeeds(f"ping -6 -c1 -W2 {hub_addr}", timeout=120)
      except Exception:
          for m in (hub, client):
              print(m.execute("ip -6 addr show; ip -6 route; " + peers_cmd + "; journalctl -u yggdrasil-ng --no-pager | tail -20")[1])
          raise

      # YGG-2: the stranger (a key the hub does not list) never gets a session, so it cannot reach the hub
      for _ in range(6):
          stranger.fail(f"ping -6 -c1 -W2 {hub_addr}")
      peers = hub.succeed("echo '{\"request\":\"getPeers\"}' | nc -U -N /run/yggdrasil-ng/admin.sock")
      assert "${id.client.public}" in peers, "the client has no session on the hub"
      assert "${id.stranger.public}" not in peers, "the stranger has a session on the hub"
    '';
  };
}
