# SPDX-License-Identifier: MIT OR Apache-2.0
# pkgs/yggdrasil-ng/package.nix
#
# Our branch of Yggdrasil-ng (the Rust rewrite of the Yggdrasil mesh router):
# upstream v0.3.2 as of PR #43 (library mode: a userspace TCP/IP stack, so the
# node can run without a TUN adapter or root, plus the `yggdrasil-proxy` binary
# with SOCKS5 and port forwards), plus small patches of ours, each an
# upstream candidate:
#
#   ng-notsent.patch         TCP_NOTSENT_LOWAT on the peer sockets, env-driven
#                            (YGG_NOTSENT_LOWAT, bytes): bounds the unsent data an
#                            outer TCP link buffers, which on a 10-40 Mbit/s uplink
#                            is seconds of queue (measured: median latency under
#                            load -40 %, and on a fast Wi-Fi LAN 23 ms to 5 ms).
#   ng-tcp-congestion.patch  the congestion control of the peer sockets by name (YGG_TCP_CONGESTION,
#                            for example bbr), logged; unset = the host's default.
#   ng-admin-framing.patch   the admin API reads a JSON value from the stream, not
#                            one line: yggdrasilctl and yggdrasil-jumper send no
#                            newline and wait for the answer.
#   ng-admin-unix.patch      the admin API can listen on a unix socket (unix:///path, mode
#                            0600) instead of only TCP, so no loopback listener is needed.
#   ng-reconnect-quick.patch the first redial after a peering that stayed up 30 s
#                            waits 100 ms instead of 2 s (a reverse proxy that
#                            resets long-lived connections costs one short gap).
#   ng-accept-wakeup.patch   (yggdrasil-stack) a TCP listener kept accepting only while
#                            the sockets `accept` last saw changed state: a socket the
#                            driver added for a new SYN never woke it, so one half-open
#                            handshake in the backlog (a client that vanished after its
#                            SYN) wedged the port silently until the backlog filled and
#                            SYNs were dropped (nixnet#8, `--remote-tcp`). New listening
#                            sockets now carry the accept waker, and a half-open
#                            handshake is reset after connect_timeout (30 s) instead of
#                            retransmitting its SYN-ACK forever and holding its slot.
#
# `static` (pkgsStatic, musl) gives a binary with no libc dependency, for hosts
# with an old glibc and no Nix (a shared hosting account).
{ lib, rustPlatform, fetchFromGitHub }:
rustPlatform.buildRustPackage {
  pname = "yggdrasil-ng-corbet";
  version = "0.3.2-pr43";
  src = fetchFromGitHub {
    owner = "Revertron";
    repo = "Yggdrasil-ng";
    rev = "bac6f29bbc729576b1f078aaea6c757e57d70202"; # PR #43 head, on top of v0.3.2
    hash = "sha256-nMTKWc5VCpT+OdSwBExRy0JXgrh9DG4TPze3Z2OQYpc=";
  };
  cargoHash = "sha256-pNB6orAoT23IxV2GVlSzK6xT4LZPPQFPcbaKM4jSJ3o=";
  patches = [
    ./ng-notsent.patch
    ./ng-tcp-congestion.patch
    ./ng-admin-framing.patch
    ./ng-admin-unix.patch
    ./ng-reconnect-quick.patch
    ./ng-accept-wakeup.patch
  ];
  # the node daemon and the library-mode proxy (the proxy needs the cli feature)
  cargoBuildFlags = [ "-p" "yggdrasil" "-p" "yggdrasil-stack" "--features" "yggdrasil-stack/cli" ];
  doCheck = false;
  meta = {
    description = "Yggdrasil-ng mesh router and library-mode proxy (our branch)";
    homepage = "https://github.com/Revertron/Yggdrasil-ng";
    license = lib.licenses.mpl20;
    mainProgram = "yggdrasil";
  };
}
