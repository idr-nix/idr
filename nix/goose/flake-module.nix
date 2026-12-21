top: {lib, ...}: {
  flake.modules.service.goose = lib.modules.importApply ./service-module.nix top;

  perSystem = {pkgs, ...}: {
    idr.packages.idr-goose = {
      package = pkgs.callPackage ./package.nix {};
      update = pkgs.writers.writeNu "update-idr-goose" ''
        ^nix flake update nixpkgs
      '';
    };
  };
}
