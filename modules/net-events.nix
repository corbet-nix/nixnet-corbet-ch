# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/net-events.nix
#
# nixnet.netEvents — generic netlink event dispatcher wrapping a caller-supplied
# `netevents` binary. One resident listener watches the kernel netlink stream
# (`ip -4 -o monitor link address route rule`) and starts registered oneshot
# systemd units according to a rendered TSV patterns file. Jobs wrap their
# ExecStart with the read-only `untilCurrent` helper so they re-run until the
# network snapshot at exit matches the snapshot at start.
{
  config,
  lib,
  options,
  pkgs,
  ...
}:

let
  cfg = config.nixnet.netEvents;
  tl = import ../lib/tooling.nix { inherit lib; };
  isSystemManager = tl.backendOf options == "system-manager";

  tools = [
    pkgs.iproute2
    pkgs.coreutils
    pkgs.gawk
    pkgs.gnugrep
    pkgs.gnused
  ];

  patternLine =
    unit: k:
    let
      parts = lib.splitString " " k;
      kind = lib.head parts;
      arg = lib.concatStringsSep " " (lib.tail parts);
    in
    "${unit}\t${kind}\t${arg}\n";

  patternsText = lib.concatStrings (
    lib.concatLists (lib.mapAttrsToList (unit: kinds: map (patternLine unit) kinds) cfg.jobs)
  );
  patternsFile = pkgs.writeText "${cfg.serviceName}.patterns" patternsText;

  ignoreFlags = lib.concatMapStringsSep " " (
    d: "--ignore-dev ${lib.escapeShellArg d}"
  ) cfg.ignoreDevices;
  untilFlags = lib.concatStringsSep " " (
    [ "until-current" ] ++ lib.optional (ignoreFlags != "") ignoreFlags ++ [ "--" ]
  );

  monitor = pkgs.runCommand "${cfg.serviceName}" { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
    makeWrapper ${cfg.package}/bin/netevents $out/bin/${cfg.serviceName} \
      --prefix PATH : ${lib.makeBinPath tools}
  '';

  until =
    pkgs.runCommand "${cfg.serviceName}-until-current" { nativeBuildInputs = [ pkgs.makeWrapper ]; }
      ''
        makeWrapper ${cfg.package}/bin/netevents $out/bin/${cfg.serviceName}-until-current \
          --prefix PATH : ${lib.makeBinPath tools} \
          --add-flags ${lib.escapeShellArg untilFlags}
      '';

  allPatterns = lib.concatLists (lib.attrValues cfg.jobs);
in
{
  options.nixnet.netEvents = {
    enable = lib.mkEnableOption "netlink event dispatcher for network jobs (netevents)";

    package = lib.mkOption {
      type = lib.types.package;
      description = "The netevents binary package providing bin/netevents.";
    };

    serviceName = lib.mkOption {
      type = lib.types.str;
      default = "nixnet-net-events";
      description = "Base systemd service name (without .service suffix) for the resident netlink listener.";
    };

    wantedBy = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ (if isSystemManager then "system-manager.target" else "multi-user.target") ];
      description = "Systemd targets that pull in the resident netlink listener.";
    };

    afterUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Units ordered before the listener (so the listener stops before undo units withdraw rules on deactivation).";
    };

    ignoreDevices = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "ygg" ];
      description = "Network device names passed via --ignore-dev to netevents until-current.";
    };

    jobs = lib.mkOption {
      type = lib.types.attrsOf (lib.types.listOf lib.types.str);
      default = { };
      example = {
        "example-routes.service" = [
          "link eth0"
          "uplink-addr"
        ];
      };
      description = "Mapping from systemd unit name (with suffix) to the list of netevents trigger patterns ('<kind>' or '<kind> <argument>').";
    };

    untilCurrent = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      description = "Path to the wrapped 'netevents until-current' executable for job ExecStart lines.";
    };

    rendered = lib.mkOption {
      type = lib.types.attrs;
      internal = true;
      readOnly = true;
      description = "Plain-data rendering for evaluation checks.";
    };
  };

  config = lib.mkIf cfg.enable {
    nixnet.netEvents.untilCurrent = "${until}/bin/${cfg.serviceName}-until-current";
    nixnet.netEvents.rendered = {
      inherit patternsText untilFlags;
      inherit (cfg) serviceName wantedBy afterUnits;
      active = cfg.jobs != { };
    };

    assertions = [
      {
        assertion = cfg.serviceName != "" && !(lib.hasSuffix ".service" cfg.serviceName);
        message = "nixnet.netEvents.serviceName must be non-empty and must not end with '.service'";
      }
      {
        assertion = lib.all (k: lib.head (lib.splitString " " k) != "") allPatterns;
        message = "nixnet.netEvents.jobs patterns must start with a non-empty event kind";
      }
    ];

    systemd.services.${cfg.serviceName} = lib.mkIf (cfg.jobs != { }) {
      description = "Start registered network jobs when netlink announces a matching change";
      wantedBy = cfg.wantedBy;
      after = cfg.afterUnits;
      environment.NET_EVENTS_PATTERNS = "${patternsFile}";
      serviceConfig = {
        Type = "simple";
        ExecStart = "${monitor}/bin/${cfg.serviceName} run";
        Restart = "always";
      };
    };
  };
}
