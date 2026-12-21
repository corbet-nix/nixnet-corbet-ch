# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/stunnel-image.nix
#
# Build-time check for lib.stunnelImage: inspects the rendered OCI
# tarballs (manifest, config, and layer listings) without requiring a
# container daemon.
{
  pkgs,
  stunnelImage,
}:

let
  defaultImg = stunnelImage { inherit pkgs; };
  customImg = stunnelImage {
    inherit pkgs;
    name = "example/stunnel";
    tag = "test";
  };
in
pkgs.runCommand "nixnet-stunnel-image-check"
  {
    nativeBuildInputs = [
      pkgs.gnutar
      pkgs.gzip
      pkgs.jq
    ];
  }
  ''
    work=$(mktemp -d)
    mkdir -p "$work/default" "$work/custom"

    tar -xf ${defaultImg} -C "$work/default"

    repoTag=$(jq -r '.[0].RepoTags[0]' "$work/default/manifest.json")
    test "$repoTag" = "nixnet/stunnel:${pkgs.stunnel.version}" || {
      echo "default image RepoTag is $repoTag, expected nixnet/stunnel:${pkgs.stunnel.version}" >&2
      exit 1
    }

    configName=$(jq -r '.[0].Config' "$work/default/manifest.json")
    test -n "$configName" && test -f "$work/default/$configName"

    user=$(jq -r '.config.User' "$work/default/$configName")
    test "$user" = "65534:65534" || {
      echo "default image User is $user, expected 65534:65534" >&2
      exit 1
    }

    entrypointCount=$(jq '.config.Entrypoint | length' "$work/default/$configName")
    test "$entrypointCount" = "1" || {
      echo "default image Entrypoint length is $entrypointCount, expected 1" >&2
      exit 1
    }

    entrypoint=$(jq -r '.config.Entrypoint[0]' "$work/default/$configName")
    case "$entrypoint" in
      */bin/stunnel) ;;
      *)
        echo "default image Entrypoint[0] is $entrypoint, expected a path ending in /bin/stunnel" >&2
        exit 1
        ;;
    esac

    : > "$work/listing.txt"
    for layer in $(jq -r '.[0].Layers[]' "$work/default/manifest.json"); do
      tar -tf "$work/default/$layer" >> "$work/listing.txt"
    done

    grep -Fq "etc/ssl/certs/ca-bundle.crt" "$work/listing.txt" \
      || grep -Fq "etc/ssl/certs/ca-certificates.crt" "$work/listing.txt" || {
      echo "default image layers do not contain a CA bundle under etc/ssl/certs/" >&2
      exit 1
    }

    grep -Fq "bin/stunnel" "$work/listing.txt" || {
      echo "default image layers do not contain bin/stunnel" >&2
      exit 1
    }

    tar -xf ${customImg} -C "$work/custom"
    customTag=$(jq -r '.[0].RepoTags[0]' "$work/custom/manifest.json")
    test "$customTag" = "example/stunnel:test" || {
      echo "custom image RepoTag is $customTag, expected example/stunnel:test" >&2
      exit 1
    }

    echo "stunnel-image check passed: default=$repoTag user=$user entrypoint=$entrypoint custom=$customTag"
    touch $out
  ''
