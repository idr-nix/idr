top: _: {
  imports = top.idr-lib.importModules ./checks top;

  # The parts of the features under nix/idr are listed here: their own flake
  # modules run in every project, which would export each part as its own.
  flake.modules.devshell.idr.imports = top.idr-lib.importApplyAll top [
    ./devshell.nix
    ../idr/deploy/devshell.nix
    ../idr/devshell/base.nix
    ../idr/modules/devshell.nix
    ../idr/qemu/devshell.nix
    ../idr/roles/devshell.nix
    ../idr/sops/devshell.nix
  ];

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
