# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/net-events.nix
#
# Build-time smoke check for modules/net-events.nix: builds the real
# makeWrapper wrappers the module generates and executes them against a
# stub `netevents` binary, under `env -i`, so the check proves the
# wrappers themselves put the tools on PATH and pass the expected
# arguments and patterns file -- not just that the rendered strings
# look right at eval time.
{
  pkgs,
  evalModules,
  moduleDir,
}:

let
  # Stub `netevents`: refuses to run unless ip, awk, grep, sed and env
  # are all reachable on PATH (checked one by one -- a single
  # multi-operand `command -v` succeeds as soon as any one of them is
  # found), then echoes its arguments and, when NET_EVENTS_PATTERNS is
  # set, the contents of that file between markers.
  neteventsStub = pkgs.runCommand "netevents-stub" { } ''
    mkdir -p $out/bin
    cat > $out/bin/netevents <<'EOF'
    #!/bin/sh
    for tool in ip awk grep sed env; do
      command -v "$tool" >/dev/null || { echo "missing tool on PATH: $tool" >&2; exit 1; }
    done
    printf 'ARG:%s\n' "$@"
    if [ -n "''${NET_EVENTS_PATTERNS:-}" ]; then
      echo PATTERNS_START
      cat "$NET_EVENTS_PATTERNS"
      echo PATTERNS_END
    fi
    EOF
    chmod +x $out/bin/netevents
  '';

  withIgnore = evalModules [
    (moduleDir + "/net-events.nix")
    {
      nixnet.netEvents = {
        enable = true;
        package = neteventsStub;
        serviceName = "custom-net-events";
        ignoreDevices = [ "wg0" ];
        jobs."example-routes.service" = [
          "link wg0"
          "uplink-addr"
        ];
      };
    }
  ];

  noIgnore = evalModules [
    (moduleDir + "/net-events.nix")
    {
      nixnet.netEvents = {
        enable = true;
        package = neteventsStub;
        serviceName = "plain-net-events";
        ignoreDevices = [ ];
        jobs."example-routes.service" = [ "uplink-addr" ];
      };
    }
  ];

  monitorService = withIgnore.systemd.services.custom-net-events;
  execStart = monitorService.serviceConfig.ExecStart;
  patternsFile = monitorService.environment.NET_EVENTS_PATTERNS;
  withIgnoreUntilCurrent = withIgnore.nixnet.netEvents.untilCurrent;
  noIgnoreUntilCurrent = noIgnore.nixnet.netEvents.untilCurrent;
in
pkgs.runCommand "nixnet-net-events-check" { } ''
  monitorOut=$(env -i NET_EVENTS_PATTERNS=${patternsFile} ${execStart}) || {
    echo "monitor wrapper failed under env -i:" >&2
    printf '%s\n' "$monitorOut" >&2
    exit 1
  }
  printf '%s\n' "$monitorOut" | grep -Fxq 'ARG:run' || {
    echo "monitor wrapper did not invoke netevents with 'run':" >&2
    printf '%s\n' "$monitorOut" >&2
    exit 1
  }
  printf 'example-routes.service\tlink\twg0' > "$TMPDIR/expected-link"
  printf 'example-routes.service\tuplink-addr\t' > "$TMPDIR/expected-uplink"
  printf '%s\n' "$monitorOut" | grep -Fxq -f "$TMPDIR/expected-link" || {
    echo "monitor wrapper did not deliver the link pattern line:" >&2
    printf '%s\n' "$monitorOut" >&2
    exit 1
  }
  printf '%s\n' "$monitorOut" | grep -Fxq -f "$TMPDIR/expected-uplink" || {
    echo "monitor wrapper did not deliver the uplink-addr pattern line:" >&2
    printf '%s\n' "$monitorOut" >&2
    exit 1
  }

  withIgnoreOut=$(env -i ${withIgnoreUntilCurrent} echo hello) || {
    echo "until-current wrapper (with --ignore-dev) failed under env -i:" >&2
    printf '%s\n' "$withIgnoreOut" >&2
    exit 1
  }
  expectedWithIgnore=$(printf 'ARG:until-current\nARG:--ignore-dev\nARG:wg0\nARG:--\nARG:echo\nARG:hello')
  if [ "$withIgnoreOut" != "$expectedWithIgnore" ]; then
    echo "until-current wrapper (with --ignore-dev) invoked netevents with unexpected arguments:" >&2
    printf '%s\n' "$withIgnoreOut" >&2
    exit 1
  fi

  noIgnoreOut=$(env -i ${noIgnoreUntilCurrent} echo hello) || {
    echo "until-current wrapper (without --ignore-dev) failed under env -i:" >&2
    printf '%s\n' "$noIgnoreOut" >&2
    exit 1
  }
  expectedNoIgnore=$(printf 'ARG:until-current\nARG:--\nARG:echo\nARG:hello')
  if [ "$noIgnoreOut" != "$expectedNoIgnore" ]; then
    echo "until-current wrapper (without --ignore-dev) invoked netevents with unexpected arguments:" >&2
    printf '%s\n' "$noIgnoreOut" >&2
    exit 1
  fi

  echo "net-events wrapper check passed"
  touch $out
''
