# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/ingress.nix
#
# nixnet.ingress — provision a Cloudflare Tunnel (public hostname ->
# local service ingress rules) plus an optional host-side DNS reconciler
# that keeps the zone's records pointed at it.
#
# Companion to `cloudflared-provider.nix` (`nixnet.cloudflared`), not a
# replacement for it: that module is a resident health WATCHDOG for an
# already-running tunnel unit (probes /ready, restarts on wedge); this
# module is what actually PROVISIONS the tunnel + its ingress + DNS in the
# first place. A host commonly wants both — set
# `nixnet.cloudflared.tunnelUnit = "cloudflared-tunnel-${config.nixnet.ingress.tunnelId}"`
# to point the watchdog at the tunnel this module creates (not wired
# automatically — nixnet's providers are independently composable by
# design, see docs/providers.md).
#
# Wraps upstream `services.cloudflared` — never reimplements cloudflared's
# own tunnel/config management.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.nixnet.ingress;
  dnsreconcilePackageFile = config._module.args.dnsreconcilePackageFile or null;
  dnsreconcilePackage =
    if dnsreconcilePackageFile == null then
      throw "nixnet: modules/ingress.nix was imported by path, so `nixnet.ingress.dnsReconcile.package` has no default: set it, or import inputs.nixnet.nixosModules.ingress (which supplies pkgs/dnsreconcile/package.nix)"
    else
      pkgs.callPackage dnsreconcilePackageFile { };
  ingressHostnames = map (rule: rule.hostname) cfg.ingress;
  duplicateIngressHostnames = lib.length ingressHostnames != lib.length (lib.unique ingressHostnames);
  reconciledHostnames =
    if cfg.dnsReconcile.enable then
      lib.filter (
        hostname: hostname == cfg.dnsReconcile.zone || lib.hasSuffix ".${cfg.dnsReconcile.zone}" hostname
      ) ingressHostnames
    else
      [ ];
  unreconciledHostnames =
    if cfg.dnsReconcile.enable then lib.subtractLists reconciledHostnames ingressHostnames else [ ];
  conflictingMgmtHostnames = lib.intersectLists ingressHostnames (
    lib.attrNames cfg.dnsReconcile.mgmtRecords
  );
  recordsJson = builtins.toJSON {
    zone = cfg.dnsReconcile.zone;
    tunnel = "${cfg.tunnelId}.cfargotunnel.com";
    foreign = cfg.dnsReconcile.foreignTunnels;
    cnames = reconciledHostnames;
    a = cfg.dnsReconcile.mgmtRecords;
  };
  recordsFile = pkgs.writeText "nixnet-ingress-dns-records.json" recordsJson;
in
{
  options.nixnet.ingress = {
    enable = lib.mkEnableOption "Cloudflare Tunnel daemon (cloudflared) for HTTPS-fronted services";

    tunnelId = lib.mkOption {
      type = lib.types.str;
      description = "Cloudflare Tunnel UUID.";
    };

    credentialsFile = lib.mkOption {
      type = lib.types.path;
      default = "/run/secrets/cloudflared-credentials.json";
      description = "Path to the tunnel credentials JSON.";
    };

    ingress = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            hostname = lib.mkOption {
              type = lib.types.str;
              description = "Public hostname.";
              example = "app.example.com";
            };
            service = lib.mkOption {
              type = lib.types.str;
              description = "Local service URL.";
              example = "http://localhost:17170";
            };
            path = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = ''
                Optional path regex filter: only matching request paths are
                routed to `service`; the rest of the hostname falls through
                to the 404 catch-all. Used to expose a single endpoint
                (e.g. a webhook receiver) of an otherwise-private service.
              '';
            };
          };
        }
      );
      default = [ ];
      description = ''
        Ingress rules mapping public hostnames to local service URLs.
        Hostnames must be unique because the upstream NixOS cloudflared
        module represents ingress as an attribute set. This module appends
        the `http_status:404` catch-all itself.
      '';
    };

    edgeIpVersion = lib.mkOption {
      type = lib.types.enum [
        "4"
        "6"
        "auto"
      ];
      default = "auto";
      description = ''
        IP version for the Cloudflare edge connection. Set "6" on a host
        that lacks public IPv4 — otherwise cloudflared tries v4 edges and
        times out.
      '';
    };

    transportProtocol = lib.mkOption {
      type = lib.types.enum [
        "quic"
        "http2"
        "auto"
      ];
      default = "auto";
      description = ''
        Tunnel transport protocol. "http2" is more compatible across
        NAT/firewalls than "quic" (UDP) — useful on a host whose IPv6 path
        occasionally drops QUIC.
      '';
    };

    dnsReconcile = {
      enable = lib.mkEnableOption ''
        host-side Cloudflare DNS reconciler — declaratively UPSERTs (never
        deletes) a proxied CNAME -> the tunnel for every `ingress` hostname,
        plus optional internal-only A-records
      '';
      package = lib.mkOption {
        type = lib.types.package;
        default = dnsreconcilePackage;
        defaultText = lib.literalExpression "pkgs.callPackage ./pkgs/dnsreconcile/package.nix { }";
        description = "The dnsreconcile binary package (published release from corbet-infra/chqz).";
      };
      recordsJson = lib.mkOption {
        type = lib.types.str;
        readOnly = true;
        internal = true;
        description = "Rendered JSON input passed to dnsreconcile via --records (read-only).";
      };
      apiTokenFile = lib.mkOption {
        type = lib.types.path;
        default = "/run/secrets/cloudflared-cf-api-token";
        description = "Path to the Cloudflare DNS-edit API token (a file containing just the token).";
      };
      zone = lib.mkOption {
        type = lib.types.str;
        description = "Cloudflare zone the records live in.";
        example = "example.com";
      };
      onCalendar = lib.mkOption {
        type = lib.types.str;
        default = "*:0/15";
        description = "systemd OnCalendar for the reconcile timer (default: every 15 min).";
      };
      foreignTunnels = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "3d48434a-a67c-460e-b552-e9efa08b79fd.cfargotunnel.com" ];
        description = ''
          CNAME targets (other tunnels, e.g. a second cluster's tunnel that its own OpenTofu workspace points names at) that mark a record as
          OWNED ELSEWHERE: when a hostname of this host's `ingress` currently points at one of these, the reconciler leaves it alone
          ("FOREIGN-OWNED") instead of flipping it back to this host's tunnel. One owner per record, enforced at run time: a generation
          of this host that is older than the move of a name (a rollback, a late deploy) can no longer undo that move.
        '';
      };

      mgmtRecords = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        example = {
          "internal-app.example.com" = "192.0.2.10";
        };
        description = ''
          Internal-only hostnames -> their INTERNAL IP, UPSERTed as
          proxied=false A-records. These do NOT go through the tunnel — for
          hostnames an overlay network (or LAN) routes to directly.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !duplicateIngressHostnames;
        message = ''
          nixnet.ingress.ingress contains the same hostname more than once.
          The upstream cloudflared module stores ingress by hostname, so a
          duplicate would be silently discarded (including a second path
          rule). Give every rule a unique hostname.
        '';
      }
    ]
    ++ lib.optionals cfg.dnsReconcile.enable [
      {
        assertion = unreconciledHostnames == [ ];
        message = ''
          nixnet.ingress.dnsReconcile is enabled, but these ingress
          hostnames are outside zone ${cfg.dnsReconcile.zone} and would be
          silently skipped: ${lib.concatStringsSep ", " unreconciledHostnames}
        '';
      }
      {
        assertion = conflictingMgmtHostnames == [ ];
        message = ''
          nixnet.ingress hostnames cannot also be declared as management
          A records: ${lib.concatStringsSep ", " conflictingMgmtHostnames}.
          DNS does not permit a CNAME and other record data at one name.
        '';
      }
    ];

    services.cloudflared = {
      enable = true;
      tunnels.${cfg.tunnelId} = {
        credentialsFile = cfg.credentialsFile;
        default = "http_status:404";
        edgeIPVersion = cfg.edgeIpVersion;
        protocol = cfg.transportProtocol;
        ingress = builtins.listToAttrs (
          map (rule: {
            name = rule.hostname;
            value =
              if rule.path == null then
                rule.service
              else
                {
                  service = rule.service;
                  path = rule.path;
                };
          }) cfg.ingress
        );
      };
    };

    # Host-side DNS reconciler. UPSERT-only (never deletes), so
    # externally-managed records in the same zone are untouched. Hostnames
    # come straight from `ingress` — publishing a new app is adding its
    # ingress rule here, nothing else.
    nixnet.ingress.dnsReconcile.recordsJson = lib.mkIf cfg.dnsReconcile.enable recordsJson;
    systemd.services.nixnet-ingress-dns-reconcile = lib.mkIf cfg.dnsReconcile.enable {
      description = "Reconcile Cloudflare DNS for the cloudflared tunnel ingress hostnames (+ mgmt A-records)";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      unitConfig.RequiresMountsFor = [ cfg.dnsReconcile.apiTokenFile ];
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = 120;
        ExecStart = "${lib.getExe cfg.dnsReconcile.package} --records ${recordsFile} --token-file ${lib.escapeShellArg (toString cfg.dnsReconcile.apiTokenFile)} --yes";
      };
    };
    systemd.timers.nixnet-ingress-dns-reconcile = lib.mkIf cfg.dnsReconcile.enable {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.dnsReconcile.onCalendar;
        OnBootSec = "2min";
        Persistent = true;
      };
    };
  };
}
