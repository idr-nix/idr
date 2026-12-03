top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [
    ./checks/connectivity.nix
    ./checks/cut-short.nix
    ./checks/isolation.nix
    ./checks/link.nix
    ./checks/lifecycle.nix
    ./checks/psk.nix
    ./checks/publish.nix
    ./checks/physical.nix
    ./checks/live-migration.nix
    ./checks/readiness-protocols.nix
    ./checks/rolling.nix
    ./checks/singleton.nix
    ./checks/transport.nix
  ];

  flake.modules = {
    nixos.mesh = lib.modules.importApply ./nixos-module.nix top;
    service.mesh = lib.modules.importApply ./service-module.nix top;
  };

  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      packages = {
        idr-mesh = pkgs.callPackage ./. {};
        idr-mesh-ca = pkgs.callPackage ./ca {};
        idr-mesh-readiness = pkgs.callPackage ./readiness {};
      };
    };
}
