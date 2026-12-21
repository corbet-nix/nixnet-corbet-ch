# SPDX-License-Identifier: MIT OR Apache-2.0
# pkgs/dnsreconcile/package.nix
#
# dnsreconcile: the released static binary from corbet-infra/chqz (tag dnsreconcile-v<version>), fetched by version and checksum; nothing is compiled here.
# To move to a new release, change `version` and `hash`: the hash is the release's SHA256SUMS line for the asset, as SRI
# (`nix hash convert --hash-algo sha256 --to sri <hex>`).
{
  lib,
  stdenvNoCC,
  fetchurl,
}:
let
  version = "0.1.0";
  target = "x86_64-unknown-linux-musl";
in
stdenvNoCC.mkDerivation {
  pname = "dnsreconcile";
  inherit version;

  src = fetchurl {
    url = "https://git.corbet.ch/corbet-infra/chqz/releases/download/dnsreconcile-v${version}/dnsreconcile-v${version}-${target}";
    hash = "sha256-rxxbQ6Bd9gM+wSC6Nq0+uwoDswm5GtLg3ng+97cZatA=";
  };

  dontUnpack = true;
  dontBuild = true;
  # the binary stays byte-identical to the release (static: nothing to patch, already stripped)
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 $src $out/bin/dnsreconcile
    runHook postInstall
  '';

  meta = {
    description = "Host-side Cloudflare DNS reconciler for tunnel ingress and management records (the released binary)";
    homepage = "https://forge.corbet.ch/corbet-infra/chqz";
    mainProgram = "dnsreconcile";
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
