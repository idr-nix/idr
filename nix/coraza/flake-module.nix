top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/lifecycle.nix];

  flake.modules.service.coraza = lib.modules.importApply ./service-module.nix top;

  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      packages.idr-coraza = pkgs.callPackage ./package.nix {};
    };
}
