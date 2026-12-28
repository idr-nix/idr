{...}: {
  perSystem = {pkgs, ...}: {
    idr.packages.idr-temporal-provision = {
      package = pkgs.callPackage ./package.nix {};
      update = pkgs.writers.writeNu "update-idr-temporal-provision" ''
        ^nix flake update nixpkgs
      '';
    };
  };
}
