# SPDX-License-Identifier: MIT OR Apache-2.0
# pkgs/yggdrasil-ng/package.nix
#
# Our build of Yggdrasil-ng (the Rust rewrite of the Yggdrasil mesh router): the node `yggdrasil` and the library-mode proxy `yggdrasil-proxy`
# (a userspace TCP/IP stack, so a node can run without a TUN adapter or root; SOCKS5 and port forwards). The released static binaries of
# cygg in corbet-infra/chqt (tag cygg-v<version>), fetched by version and checksum; nothing is compiled here. They are upstream v0.3.2 as of PR #43 plus six small patches of
# ours, each an upstream candidate; the pinned commit, the patches in the order they apply and what each one does are in corbet-infra/chqt under cygg/
# (patches/yggdrasil-ng and its README). To move to a new release, change `version` and the hashes of this package and of pkgs/cygg together:
# each hash is the release's SHA256SUMS line for the asset, as SRI (`nix hash convert --hash-algo sha256 --to sri <hex>`).
#
# The binaries are static (musl): they need no libc, so the package runs on a host with an old glibc and no Nix (a shared hosting account) as well.
{ lib, stdenvNoCC, fetchurl }:
let
  version = "0.1.1";
  target = "x86_64-unknown-linux-musl";
  release = "https://git.corbet.ch/corbet-infra/chqt/releases/download/cygg-v${version}";
  asset = name: hash: fetchurl {
    url = "${release}/${name}-v${version}-${target}";
    inherit hash;
  };
  yggdrasil = asset "yggdrasil" "sha256-b/CscVNQp4Cts0hfVwj1phnkqwfjgVUnHduMC6Y0D44=";
  yggdrasil-proxy = asset "yggdrasil-proxy" "sha256-/MNqDB8d0oKLcW0c4vb6EeA9Q5TRqkBeveKNiupivj0=";
in
stdenvNoCC.mkDerivation {
  pname = "yggdrasil-ng-corbet";
  # the upstream version, then the revision of the pull request the build starts from
  version = "0.3.2-pr43";

  dontUnpack = true;
  dontBuild = true;
  # the binaries stay byte-identical to the release (static: nothing to patch, already stripped)
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 ${yggdrasil} $out/bin/yggdrasil
    install -Dm755 ${yggdrasil-proxy} $out/bin/yggdrasil-proxy
    runHook postInstall
  '';

  meta = {
    description = "Yggdrasil-ng mesh router and library-mode proxy (our build, the released binaries)";
    homepage = "https://forge.corbet.ch/corbet-infra/chqt";
    license = lib.licenses.mpl20;
    mainProgram = "yggdrasil";
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
