{
  lib,
  stdenvNoCC,
  dockerTools,
  linkFarm,
}: let
  release = lib.importJSON ./release.json;
  images = {cilium-operator = (lib.importJSON ../cilium/release.json).operator.image;} // release.images;
  arch = stdenvNoCC.hostPlatform.go.GOARCH;
  archives = lib.mapAttrs (_: image:
    dockerTools.pullImage {
      inherit arch;
      inherit (image) imageName imageDigest finalImageTag;
      hash = image.hashes.${arch};
    })
  images;
in
  (linkFarm "kubernetes-addons" archives).overrideAttrs {
    passthru = {inherit archives images;};
    meta.platforms = ["x86_64-linux" "aarch64-linux"];
  }
