top: {flake-parts-lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.devshell.idr = flake-parts-lib.importApply ./devshell.nix top;

  perSystem = {
    lib,
    pkgs,
    ...
  }: {
    legacyPackages.idrOfflineDependencies = import ./offline-deps.nix {
      inherit lib pkgs;
      idr = top.self;
    };
  };
}
