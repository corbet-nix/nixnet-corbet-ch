# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/firewall-atomic-reload.nix
#
# nixnet.firewallAtomicReload — atomic per-table reload of the NixOS
# iptables firewall via a caller-supplied `fwreload` package. The stock
# NixOS reload first inserts `INPUT -j nixos-drop`, rebuilds the
# `nixos-*` chains, then removes that jump again, which drops traffic
# for roughly half a second on every reload. `fwreload firewall-reload`
# instead replaces the `nixos-*` chains in one `iptables-restore
# --noflush` transaction per table and falls back to the generated
# stock reload script below when a structural change requires it.
#
# NixOS-only, and active only on the iptables backend
# (`networking.firewall.enable && !networking.nftables.enable`); on an
# nftables host, or with `enable = false`, importing this module is a
# clean no-op that never forces `package`. The `package` option is
# supplied by the caller (the public/private seam matching
# mesh-gateway.nix and net-events.nix): this module fetches nothing.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.nixnet.firewallAtomicReload;
  fw = config.networking.firewall;

  active = cfg.enable && fw.enable && !config.networking.nftables.enable;

  # Mirrors NixOS's firewall-iptables.nix reload step by step, taking
  # $1 = start script and $2 = stop script, so `fwreload` can fall back
  # to exactly the stock behaviour when an atomic replace is not
  # possible.
  stockReload = pkgs.writeShellScript "firewall-reload-stock" ''
    start=''${1:?start script}; stop=''${2:?stop script}
    ip46tables() {
      iptables -w "$@"
      ${lib.optionalString config.networking.enableIPv6 ''ip6tables -w "$@"''}
    }
    ip46tables -D INPUT -j nixos-drop 2>/dev/null || true
    ip46tables -F nixos-drop 2>/dev/null || true
    ip46tables -X nixos-drop 2>/dev/null || true
    ip46tables -N nixos-drop
    ip46tables -A nixos-drop -j DROP
    ip46tables -A INPUT -j nixos-drop
    ${fw.extraStopCommands}
    if "$start"; then
      ip46tables -D INPUT -j nixos-drop 2>/dev/null || true
    else
      echo "Failed to reload firewall... Stopping"
      "$stop"
      exit 1
    fi
  '';
in
{
  options.nixnet.firewallAtomicReload = {
    enable = lib.mkEnableOption "atomic per-table reload of the NixOS iptables firewall (falling back to stock reload on structural changes)";

    package = lib.mkOption {
      type = lib.types.package;
      description = "The fwreload binary package providing bin/fwreload.";
    };

    rendered = lib.mkOption {
      type = lib.types.attrs;
      internal = true;
      readOnly = true;
      description = "Plain-data rendering for evaluation checks.";
    };
  };

  config = lib.mkMerge [
    {
      # Always safe to read even when disabled, without forcing
      # `cfg.package`.
      nixnet.firewallAtomicReload.rendered = {
        inherit active;
        enableIPv6 = config.networking.enableIPv6;
      };
    }

    (lib.mkIf active {
      systemd.services.firewall = {
        path = [ pkgs.util-linux ];
        environment = {
          IPTABLES_SAVE = "${fw.package}/bin/iptables-save";
          IP6TABLES_SAVE = "${fw.package}/bin/ip6tables-save";
          IPTABLES_RESTORE = "${fw.package}/bin/iptables-restore";
          IP6TABLES_RESTORE = "${fw.package}/bin/ip6tables-restore";
          UNSHARE = "${pkgs.util-linux}/bin/unshare";
          SYSTEMCTL = "${config.systemd.package}/bin/systemctl";
        };
        serviceConfig.ExecReload = lib.mkForce "@${cfg.package}/bin/fwreload firewall-reload ${stockReload}";
      };
    })
  ];
}
