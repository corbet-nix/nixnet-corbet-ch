# SPDX-License-Identifier: MIT OR Apache-2.0
# lib/stunnel-image.nix
#
# Minimal non-root OCI image running upstream stunnel with the CA bundle.
# Consumers pass their own `pkgs` and optional `name`/`tag` so downstream
# clusters can match their local image coordinate without leaking private
# names into this public repository.
{
  pkgs,
  name ? "nixnet/stunnel",
  tag ? pkgs.stunnel.version,
}:
pkgs.dockerTools.buildLayeredImage {
  inherit name tag;
  contents = [ pkgs.cacert ];
  config = {
    Entrypoint = [ "${pkgs.stunnel}/bin/stunnel" ];
    User = "65534:65534";
  };
}
