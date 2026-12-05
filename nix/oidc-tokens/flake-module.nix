top: {lib, ...}: {
  flake.modules.nixos.oidc-tokens = lib.modules.importApply ./nixos-module.nix top;
  flake.modules.service.oidc-tokens = lib.modules.importApply ./service-module.nix top;

  imports = top.idr-lib.importApplyAll top [./checks/evaluation.nix];

  perSystem = {pkgs, ...}: {
    packages.idr-oidc-login = pkgs.callPackage ./login {};
  };
}
