# SPDX-License-Identifier: MIT OR Apache-2.0
# pkgs/nixnet/package.nix
#
# nixnetd and nixnetctl: the released static binaries of corbet-libre/cnwk, fetched by version and checksum; nothing is compiled here.
# To move to a new release, change `version` and both hashes together: each hash is the release's SHA256SUMS line for the asset, as SRI
# (`nix hash convert --hash-algo sha256 --to sri <hex>`).
{ lib, stdenvNoCC, fetchurl }:
let
  version = "0.1.0";
  target = "x86_64-unknown-linux-musl";
  release = "https://git.corbet.ch/corbet-libre/cnwk/releases/download/v${version}";
  asset = name: hash: fetchurl {
    url = "${release}/${name}-v${version}-${target}";
    inherit hash;
  };
  nixnetd = asset "nixnetd" "sha256-Tz6NcOOtMnYJ2bi30u2QMBN3mYE1aZtWuDS7oOlt5Dk=";
  nixnetctl = asset "nixnetctl" "sha256-v3IC9mKvgm3IiGqLIO6njO/Ir7qO5anZjOpAd6QF/hk=";
in
stdenvNoCC.mkDerivation {
  pname = "nixnet";
  inherit version;

  dontUnpack = true;
  dontBuild = true;
  # the binaries stay byte-identical to the release (static: nothing to patch, already stripped)
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 ${nixnetd} $out/bin/nixnetd
    install -Dm755 ${nixnetctl} $out/bin/nixnetctl
    runHook postInstall
  '';

  meta = {
    description = "Provider-agnostic transport failover daemon and its status CLI (the released binaries)";
    homepage = "https://forge.corbet.ch/corbet-libre/cnwk";
    license = with lib.licenses; [ mit asl20 ];
    mainProgram = "nixnetd";
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
