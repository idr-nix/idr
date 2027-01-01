top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.service.goose = lib.modules.importApply ./service-module.nix top;

  # Not in idr.packages: its version follows nixpkgs' goose.
  perSystem = {pkgs, ...}: let
    idr-goose = pkgs.callPackage ./package.nix {};
  in {
    packages = lib.optionalAttrs (lib.meta.availableOn pkgs.stdenv.hostPlatform idr-goose) {inherit idr-goose;};
  };
}
