_: {
  perSystem = {pkgs, ...}: {
    idr.packages.idr-gatus-guard = {
      package = pkgs.callPackage ./package.nix {};
      update = pkgs.writers.writeNu "update-idr-gatus-guard" ''
        ^nix flake update nixpkgs
      '';
    };
  };
}
