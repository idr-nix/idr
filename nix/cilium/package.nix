{
  lib,
  stdenvNoCC,
  fetchurl,
  linkFarm,
  release ? lib.importJSON ./release.json,
  ...
}: let
  arch =
    if stdenvNoCC.hostPlatform.isAarch64
    then "arm64"
    else "amd64";
  image = release.images.${arch};
  layers = map (digest:
    fetchurl {
      name = "agent-layer.tar.gz";
      url = "https://quay.io/v2/cilium/cilium/blobs/${digest}";
      sha256 = lib.removePrefix "sha256:" digest;
    })
  image.layers;
in
  stdenvNoCC.mkDerivation {
    pname = "cilium";
    inherit (release) version;
    dontUnpack = true;
    # The image supplies its own dynamic linker, toolchain and absolute symlinks.
    dontFixup = true;
    installPhase = ''
      mkdir "$out"
      for layer in ${lib.concatStringsSep " " layers}; do
        tar --no-same-owner -xzf "$layer" -C "$out"
      done
      # Layer extraction is sufficient only for additive images.
      test -z "$(find "$out" -name '.wh.*' -print -quit)"
      test -x "$out/usr/bin/cilium-agent"
      test -x "$out/usr/bin/cilium-dbg"
      test -x "$out/opt/cni/bin/cilium-cni"
      test -x "$out/usr/local/bin/clang"
      test -d "$out/var/lib/cilium/bpf"
    '';
    passthru = {
      inherit (image) digest;
      crds = linkFarm "cilium-${release.version}-crds" (map (file: {
          inherit (file) name;
          path = fetchurl {inherit (file) url sha256;};
        })
        release.crds);
    };
    meta.platforms = ["x86_64-linux" "aarch64-linux"];
  }
