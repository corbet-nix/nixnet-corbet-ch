# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/vm/yggdrasil-ckr-mixed-role.nix -- YGG-7.
#
# A mesh node that is at the same time (a) the gateway of a network behind it, (b) the holder of its own routed /32 address on the
# mesh interface and (c) a client of another gateway. Two such nodes (A, B) and a pure client (C): the shape of a home server (gateway of the
# home site, client of a remote site) and of a node at that remote site. All tables are per-key unique. Steps: every direction
# reachable with the real source addresses; source binding in the mixed case; a restart of A's daemon recovers alone (the time
# is printed); a covering range and a more specific address under different keys (the outcome of the daemon is printed, and the
# test fails with the journal if it refuses). The fixture identities are disposable.
{ pkgs }:

let
  diag = import ./yggdrasil-ckr-diag.nix;
  ifn = "ygg"; # the mesh interface, set on every node below
  ng = pkgs.callPackage ../../pkgs/yggdrasil-ng/package.nix { };
  id = {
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


  # vlan 1 carries the mesh links (meshA .1, meshB .2, meshC .3: the harness numbers the underlay addresses by the alphabetical order of ALL node names, so the two LAN hosts are named to sort last);
  # vlan 2 is network NA behind A (hostA), vlan 3 is network NB behind B (hostB)
  uri = ip: key: "tcp://${ip}:5351?key=${key}&maxbackoff=5s";
  na = "10.50.1.0/24";
  nb = "10.50.2.0/24";
  ad = "10.99.0.1"; # own routed address of A, B, C (/32 each)
  bd = "10.99.0.2";
  cd = "10.99.0.3";
  inNb = "10.50.2.9"; # an address inside NB that belongs to C (step 4)

  # a service bound to a mesh address: it must survive a restart of the daemon (the address disappears and returns), so it retries
  service = name: bind: port: { pkgs, ... }: {
    systemd.services.${name} = {
      wantedBy = [ "multi-user.target" ];
      after = [ "yggdrasil-ng.service" ];
      path = [ pkgs.socat ];
      serviceConfig = { Restart = "always"; RestartSec = 1; };
      script = "exec socat TCP4-LISTEN:${toString port},bind=${bind},reuseaddr,fork SYSTEM:'echo $SOCAT_PEERADDR >> /tmp/${name}.log'";
    };
  };

  # the forward counters: packets that came in through the tunnel, per inner source (the daemon's drop shows as a counter that stays put)
  counters = srcs: {
    networking.nftables.enable = true;
    networking.nftables.tables.ckr = {
      family = "ip";
      content = ''
        chain ckrforward {
          type filter hook forward priority filter; policy accept;
          ${pkgs.lib.concatMapStringsSep "\n          " (s: ''iifname "${ifn}" ip saddr ${s} counter'') srcs}
        }
      '';
    };
  };

  # A and B are the same machine twice: a gateway of its own network, the holder of its own address, a client of the other one
  tableA = withOverlap: {
    ${id.b.public} = [ nb "${bd}/32" ];
    ${id.c.public} = [ "${cd}/32" ] ++ pkgs.lib.optional withOverlap "${inNb}/32";
  };
  tableB = {
    ${id.a.public} = [ na "${ad}/32" ];
    ${id.c.public} = [ "${cd}/32" ];
  };

  mesh = name: own: lanIp: listenIp: peers: allowed: table: { lib, ... }: {
    virtualisation.vlans = [ 1 (if name == "a" then 2 else 3) ];
    environment.systemPackages = [ pkgs.socat pkgs.tcpdump ];
    networking.interfaces.eth2.ipv4.addresses = lib.mkForce [ { address = lanIp; prefixLength = 24; } ];
    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
    nixnet.yggdrasilNg = {
      enable = true;
      package = ng;
      interface = ifn;
      listen = [ "tcp://${listenIp}:5351" ];
      inherit peers;
      allowedPublicKeys = allowed;
      expectedPublicKey = id.${name}.public;
      ckr = {
        enable = true;
        addresses = [ "${own}/32" ];
        remoteSubnets = table;
      };
    };
  };
in
{
  name = "yggdrasil-ckr-mixed-role";
  behaviours = [ "YGG-7" ];
  requiresModules = [ "yggdrasil-ng.nix" ];
  requiresOptions = [
    [ "nixnet" "yggdrasilNg" "enable" ]
    [ "nixnet" "yggdrasilNg" "ckr" "enable" ]
  ];

  test = { modules, baseline }: {
    name = "nixnet-yggdrasil-ckr-mixed-role";
    nodes = {
      mesha = { lib, ... }: {
        imports = [
          modules.yggdrasil-ng baseline (identityUnit id.a)
          (mesh "a" ad "10.50.1.1" "192.168.1.1" [ ] [ id.b.public id.c.public ] (tableA false))
          (counters [ bd cd "10.50.2.2" ])
          (service "svc-a" ad 7001)
        ];
        # step 4: the same table plus one address inside NB under C's key
        specialisation.overlap.configuration.nixnet.yggdrasilNg.ckr.remoteSubnets = lib.mkForce (tableA true);
      };
      meshb = { ... }: {
        imports = [
          modules.yggdrasil-ng baseline (identityUnit id.b)
          (mesh "b" bd "10.50.2.1" "192.168.1.2" [ (uri "192.168.1.1" id.a.public) ] [ id.a.public id.c.public ] tableB)
          (counters [ ad cd "10.50.1.2" ])
          (service "svc-b" bd 7001)
        ];
      };
      meshc = { ... }: {
        imports = [ modules.yggdrasil-ng baseline (identityUnit id.c) (service "svc-c" cd 7001) (service "svc-c9" inNb 7002) ];
        virtualisation.vlans = [ 1 ];
        environment.systemPackages = [ pkgs.socat pkgs.tcpdump ];
        nixnet.yggdrasilNg = {
          enable = true;
          package = ng;
          interface = ifn;
          peers = [ (uri "192.168.1.1" id.a.public) (uri "192.168.1.2" id.b.public) ];
          allowedPublicKeys = [ id.a.public id.b.public ];
          expectedPublicKey = id.c.public;
          ckr = {
            enable = true;
            addresses = [ "${cd}/32" "${inNb}/32" ];
            remoteSubnets = {
              ${id.a.public} = [ na "${ad}/32" ];
              ${id.b.public} = [ nb "${bd}/32" ];
            };
          };
        };
      };
      zlana = { ... }: {
        imports = [ baseline (service "svc-ha" "0.0.0.0" 7000) ];
        virtualisation.vlans = [ 2 ];
        networking.interfaces.eth1.ipv4.addresses = pkgs.lib.mkForce [ { address = "10.50.1.2"; prefixLength = 24; } ];
        networking.interfaces.eth1.ipv4.routes = [
          { address = "10.50.2.0"; prefixLength = 24; via = "10.50.1.1"; }
          { address = "10.99.0.0"; prefixLength = 24; via = "10.50.1.1"; }
        ];
        networking.firewall.enable = false;
        environment.systemPackages = [ pkgs.socat ];
      };
      zlanb = { ... }: {
        imports = [ baseline (service "svc-hb" "0.0.0.0" 7000) ];
        virtualisation.vlans = [ 3 ];
        networking.interfaces.eth1.ipv4.addresses = pkgs.lib.mkForce [ { address = "10.50.2.2"; prefixLength = 24; } ];
        networking.interfaces.eth1.ipv4.routes = [
          { address = "10.50.1.0"; prefixLength = 24; via = "10.50.2.1"; }
          { address = "10.99.0.0"; prefixLength = 24; via = "10.50.2.1"; }
        ];
        networking.firewall.enable = false;
        environment.systemPackages = [ pkgs.socat ];
      };
    };

    testScript = ''
      ${diag.testPrelude ifn}
      import time

      def fwd(m, src):
          # packets this gateway saw coming in through the tunnel from this inner source
          return nft_packets(m, "ckrforward", "ip saddr %s " % src)

      def tcp(m, dst, port):
          return m.execute("echo hi | socat -T2 - TCP:%s:%d" % (dst, port))[0] == 0

      def seen(m, unit):
          return m.succeed("sort -u /tmp/%s.log 2>/dev/null || true" % unit).split()

      # every direction of step 2 as (machine, destination, port); the answer is the TCP connect itself
      PROBES = [
          (meshc, "10.50.1.2", 7000),    # C -> host behind A
          (meshc, "10.50.2.2", 7000),    # C -> host behind B
          (zlana, "10.50.2.2", 7000),     # host behind A -> host behind B, through both gateways
          (zlanb, "10.50.1.2", 7000),
          (mesha, "10.50.2.2", 7000),    # A as a client of B
          (meshb, "10.50.1.2", 7000),
          (mesha, "${bd}", 7001),        # own address <-> own address
          (meshb, "${ad}", 7001),
          (meshc, "${ad}", 7001),        # C's address <-> A's own address (the service keeps its address and port)
          (mesha, "${cd}", 7001),
          (meshc, "${bd}", 7001),
          (meshb, "${cd}", 7001),
      ]

      def failing():
          return [(m.name, d, p) for (m, d, p) in PROBES if not tcp(m, d, p)]

      try:
          start_all()
          for m in (mesha, meshb, meshc, zlana, zlanb):
              m.wait_for_unit("multi-user.target", timeout=120)
          for m in (mesha, meshb, meshc):
              m.wait_for_unit("yggdrasil-ng.service", timeout=120)
          wait_peers(mesha, ["${id.b.public}", "${id.c.public}"])
          wait_peers(meshb, ["${id.a.public}", "${id.c.public}"])
          wait_peers(meshc, ["${id.a.public}", "${id.b.public}"])
          for m, port in ((zlana, 7000), (zlanb, 7000), (mesha, 7001), (meshb, 7001), (meshc, 7001)):
              m.wait_until_succeeds("ss -ltn | grep -q ':%d '" % port, timeout=60)

          # 2. every direction works, with the real source addresses
          deadline = time.monotonic() + 120
          while failing():
              assert time.monotonic() < deadline, "not reachable after 120 s: %s" % failing()
              meshc.sleep(2)
          print("sources seen by the host behind A: %s" % seen(zlana, "svc-ha"))
          print("sources seen by the host behind B: %s" % seen(zlanb, "svc-hb"))
          assert seen(zlana, "svc-ha") == sorted(["10.50.2.2", "${bd}", "${cd}"]), seen(zlana, "svc-ha")
          assert seen(zlanb, "svc-hb") == sorted(["10.50.1.2", "${ad}", "${cd}"]), seen(zlanb, "svc-hb")
          assert seen(mesha, "svc-a") == sorted(["${bd}", "${cd}"]), seen(mesha, "svc-a")
          assert seen(meshb, "svc-b") == sorted(["${ad}", "${cd}"]), seen(meshb, "svc-b")
          assert seen(meshc, "svc-c") == sorted(["${ad}", "${bd}"]), seen(meshc, "svc-c")

          # 3. source binding in the mixed case: counters of the gateways, as deltas around a spoofed burst
          # (i) C claims B's address towards NA: A has it under B's key only
          meshc.succeed("ip addr add ${bd}/32 dev lo")
          b0, c0 = fwd(mesha, "${bd}"), fwd(mesha, "${cd}")
          meshc.execute("ping -c3 -W1 -I ${bd} 10.50.1.2")
          assert fwd(mesha, "${bd}") == b0, "A forwarded a packet of C with B's source"
          meshc.succeed("ip addr del ${bd}/32 dev lo")
          meshc.succeed("ping -c1 -W2 10.50.1.2")  # control: C's own address
          assert fwd(mesha, "${cd}") > c0
          # (ii) A, as a client of B, claims C's address towards NB: B has it under C's key only
          mesha.succeed("ip addr add ${cd}/32 dev lo")
          bc0, ba0 = fwd(meshb, "${cd}"), fwd(meshb, "${ad}")
          mesha.execute("ping -c3 -W1 -I ${cd} 10.50.2.2")
          assert fwd(meshb, "${cd}") == bc0, "B forwarded a packet of A with C's source"
          mesha.succeed("ip addr del ${cd}/32 dev lo")
          mesha.succeed("ping -c1 -W2 10.50.2.2")  # control: A's own address
          assert fwd(meshb, "${ad}") > ba0
          assert not failing(), failing()

          # 5. a restart of the daemon on A: everything recovers, B and C are not touched
          inv = lambda m: m.succeed("systemctl show -p InvocationID --value yggdrasil-ng.service").strip()
          before_b, before_c = inv(meshb), inv(meshc)
          t0 = time.monotonic()
          mesha.succeed("systemctl restart yggdrasil-ng.service")
          while failing():
              assert time.monotonic() - t0 < 180, "no recovery after 180 s: %s" % failing()
              meshc.sleep(1)
          print("RECOVERY after a restart of A's daemon: %.1f s (all %d probes)" % (time.monotonic() - t0, len(PROBES)))
          assert inv(meshb) == before_b and inv(meshc) == before_c

          # 4. a covering range and a more specific address under different keys (A: NB under B, ${inNb} under C)
          out = mesha.execute("/run/current-system/specialisation/overlap/bin/switch-to-configuration test")
          print("switch to the overlapping table: exit %d\n%s" % (out[0], out[1]))
          for _ in range(30):
              if mesha.execute("systemctl is-active yggdrasil-ng.service")[1].strip() == "active":
                  break
              mesha.sleep(1)
          state = mesha.execute("systemctl is-active yggdrasil-ng.service")[1].strip()
          print("OVERLAP daemon state: %s" % state)
          print(mesha.execute("journalctl -u yggdrasil-ng --no-pager | tail -15")[1])
          if state == "active":
              t1 = time.monotonic()
              while failing():
                  assert time.monotonic() - t1 < 180, "no recovery with the overlap: %s" % failing()
                  meshc.sleep(1)
              # longest prefix wins: ${inNb} is C's, the rest of NB is B's
              assert tcp(mesha, "${inNb}", 7002)
              assert seen(meshc, "svc-c9") == ["${ad}"], seen(meshc, "svc-c9")
              assert tcp(mesha, "10.50.2.2", 7000)
              print("OVERLAP: the daemon starts; ${inNb} answers on C, 10.50.2.2 on the host behind B")
          else:
              print("OVERLAP REFUSED by the daemon (state %s); the exact error is in the journal above" % state)
          mesha.succeed("/run/booted-system/bin/switch-to-configuration test")
          mesha.wait_for_unit("yggdrasil-ng.service", timeout=60)
          # the test must end on the working table whatever step 4 found: failing() proves the rest still holds
          t2 = time.monotonic()
          while failing():
              assert time.monotonic() - t2 < 180, "no recovery after switching back: %s" % failing()
              meshc.sleep(1)
          assert state == "active", "the daemon refused a covering range plus a more specific address under different keys (see OVERLAP above)"
      except BaseException:
          diag(mesha, meshb, meshc)
          raise
    '';
  };
}
