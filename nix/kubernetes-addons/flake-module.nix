_: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    idr.packages.kubernetes-addons = {
      package = pkgs.callPackage ./package.nix {};
      update = pkgs.writers.writeNu "update-kubernetes-addons" {
        makeWrapperArgs = [
          "--prefix"
          "PATH"
          ":"
          (lib.makeBinPath [pkgs.skopeo pkgs.nix-prefetch-docker])
          "--set"
          "COREDNS_TEMPLATE"
          "${pkgs.kubernetes.src}/cluster/addons/dns/coredns/coredns.yaml.base"
        ];
      } (builtins.readFile ./lock-image.nu + builtins.readFile ./update.nu);
    };
  };
}
