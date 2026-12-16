pkgs: let
  inherit (pkgs) lib;
  release = builtins.fromJSON (builtins.readFile ./release.json);
  arch = pkgs.stdenv.hostPlatform.go.GOARCH;
  charts = lib.mapAttrs (driver: hash:
    pkgs.fetchurl {
      url = "https://ceph.github.io/csi-charts/${driver}/ceph-csi-${driver}-${release.version}.tgz";
      inherit hash;
    })
  release.charts;
  images = lib.mapAttrs (ref: platforms: let
    parts = lib.splitString ":" ref;
  in
    pkgs.dockerTools.pullImage {
      imageName = lib.head parts;
      finalImageTag = lib.last parts;
      inherit (platforms.${arch}) imageDigest hash;
    })
  release.images;
in
  pkgs.linkFarm "ceph-csi-${release.version}" {
    "rbd.tgz" = charts.rbd;
    "cephfs.tgz" = charts.cephfs;
  }
  // {
    inherit images;
    inherit (pkgs) ceph;
    host = pkgs.callPackage ./node {};
    # The driver on the host has the version of the controllers in the cluster.
    driver = pkgs.ceph-csi.overrideAttrs (old: {
      inherit (release) version;
      src = old.src.override {
        tag = "v${release.version}";
        hash = release.source;
      };
    });
  }
