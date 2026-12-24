# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/vm/default.nix — the behaviour check set.
#
# Mostly VM tests, plus the REFUSAL checks for the behaviours that are decided on
# the build host and therefore never boot anything (see ./lib.nix's header). Both
# kinds are registered identically, because what this directory is FOR is binding
# a behaviour id to evidence; which instrument produced the evidence is the
# spec's business.
#
# Each test file returns a SPEC (name, the BEHAVIORS.md ids it proves, what it
# needs from modules/, and the runNixOSTest argument and/or refusal cases).
# Assembling them here
# rather than exporting derivations directly is what lets `../coverage.nix`
# answer TEST-1 mechanically: the id set is data, not a comment.
#
# Every test is exposed twice -- once as `vm-<slug>`, once under each behaviour
# id it proves, so `nix build .#checks.<system>.FW-3` names the behaviour rather
# than the file someone happened to put it in. Same derivation both ways; Nix
# builds it once.

{
  pkgs,
  nixpkgs,
  moduleDir,
  nixnetPackageFile,
  cyggPackage ? null,
}:

let
  lib = pkgs.lib;
  harness = import ./lib.nix { inherit pkgs nixpkgs moduleDir nixnetPackageFile; };

  specs = map (f: import f { inherit pkgs; }) [
    ./dhcp-addressing.nix
    ./firewall-apply-failure.nix
    ./firewall-autorevert.nix
    ./firewall-foreign-table.nix
    ./firewall-reconcile.nix
    ./hosts-single-writer.nix
    ./lastknowngood-staleness.nix
    ./qos-cake-latency.nix
    ./qos-encap-facts.nix
    ./qos-forwarded-encap.nix
    ./qos-htb-latency.nix
    ./qos-refusals.nix
    ./qos-tunnel.nix
    ./wireguard-transit.nix
    ./wireless-association.nix
    ./wireless-backend-boundary.nix
    ./wireless-declaration.nix
    ./wireless-outranks-modem.nix
    ./wireless-power-policy.nix
    ./wireless-secret-handling.nix
    ./yggdrasil-mesh.nix
    ./yggdrasil-ckr.nix
    ./yggdrasil-ckr-failover.nix
    ./yggdrasil-ckr-source-binding.nix
    ./yggdrasil-ckr-mixed-role.nix
  ] ++ [ (import ./yggdrasil-ckr-autofailover.nix { inherit pkgs cyggPackage; }) ];

  built = map (s: s // { drv = harness.mkTest s; }) specs;

  # A spec with a `test` boots machines. One that declares only refusals is evaluation and boots none.
  bootsMachines = s: s ? test;

  # Each check under its `vm-` name and under the behaviour ids it claims.
  named =
    list:
    builtins.listToAttrs (
      lib.concatMap (
        s:
        map (name: {
          inherit name;
          value = s.drv;
        }) ([ "vm-${s.name}" ] ++ s.behaviours)
      ) list
    );

  # The refusal half of a spec that has both, by itself, so that it stays in the checks every run builds.
  refusalHalves = builtins.listToAttrs (
    map (s: {
      name = "refusals-${s.name}";
      value = harness.mkTest (removeAttrs s [ "test" ]);
    }) (builtins.filter (s: s ? test && s ? refusals) specs)
  );

  covered = lib.concatMap (s: s.behaviours) built;

  # A behaviour id claimed by two tests is a merge accident, not a feature: the
  # alias attribute would silently keep one of them and the coverage report
  # would count the id as proven by whichever won.
  duplicates = lib.subtractLists (lib.unique covered) covered;
in
assert lib.assertMsg (duplicates == [ ])
  "checks/vm: behaviour id(s) claimed by more than one test: ${lib.concatStringsSep ", " duplicates}";
{
  gating = named (builtins.filter (s: !bootsMachines s) built) // refusalHalves;
  onDemand = named (builtins.filter bootsMachines built);
  inherit covered;
}
