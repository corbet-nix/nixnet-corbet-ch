# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/vm/qos-refusals.nix -- QOS-5.
#
# A configuration that cannot shape must fail on the build host, naming the mistake. Nothing
# boots, so this is the refusal kind of check (see ./lib.nix), with a control case that must
# evaluate clean -- a set that only refuses cannot tell a working module from a broken one.
{ pkgs }:

{
  name = "qos-refusals";
  behaviours = [ "QOS-5" ];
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
  ];

  refusals =
    { modules, evalBaseline }:
    let
      qos = extra: [
        modules.qos
        {
          nixnet.qos = {
            enable = true;
            uplink = "eth0";
            rate = 1000;
          }
          // extra;
        }
      ];
    in
    [
      {
        name = "control: a measured rate and the defaults evaluate clean";
        modules = qos { };
        expect = null;
      }
      {
        name = "control: a tunnel and header-only rules evaluate clean";
        modules = qos {
          tunnels.wg0.rate = 400;
          classes.bulk.match = [
            {
              protocol = "tcp";
              dport = [ 22 ];
              dst = [ "192.0.2.0/24" ];
            }
          ];
        };
        expect = null;
      }
      {
        name = "control: a label tunnel with a VXLAN port evaluates clean";
        modules = qos { tunnels.cilium_vxlan.vxlanPort = 8472; };
        expect = null;
      }
      {
        name = "a VXLAN port on a shaped tunnel";
        modules = qos {
          tunnels.cilium_vxlan = {
            rate = 400;
            vxlanPort = 8472;
          };
        };
        expect = "`vxlanPort` belongs to a label tunnel";
      }
      {
        name = "no rate";
        modules = [
          modules.qos
          {
            nixnet.qos = {
              enable = true;
              uplink = "eth0";
            };
          }
        ];
        expect = "nixnet.qos.rate is required";
      }
      {
        name = "duplicate priorities";
        modules = qos { classes.app.priority = 1; };
        expect = "class priorities must be unique";
      }
      {
        name = "shares above 100 percent";
        modules = qos {
          classes.extra = {
            priority = 6;
            share = 20;
          };
        };
        expect = "add up to more than 100";
      }
      {
        name = "ports without a protocol";
        modules = qos {
          classes.control.match = [ { dport = [ 22 ]; } ];
        };
        expect = "needs a protocol";
      }
      {
        name = "ports exclusive with dport";
        modules = qos {
          classes.control.match = [
            {
              protocol = "tcp";
              ports = [ 1 ];
              dport = [ 2 ];
            }
          ];
        };
        expect = "exclusive";
      }
      {
        name = "an empty rule would claim every packet";
        modules = qos { classes.bulk.match = [ { } ]; };
        expect = "empty match rule";
      }
      {
        name = "a socket-only rule on a tunnel";
        modules = qos {
          tunnels.wg0.rate = 400;
          classes.bulk.match = [ { cgroup = "system.slice/x.service"; } ];
        };
        expect = "tunnels classify with tc filters";
      }
      {
        name = "an unknown default class";
        modules = qos { defaultClass = "nope"; };
        expect = "is not a declared class";
      }
      {
        name = "a table another module owns";
        modules = qos { table = "nixnet-overlay"; };
        expect = "another nixnet module renders into";
      }
    ];
}
