top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/evaluation.nix ./checks/handoff.nix];

  flake.modules = {
    nixos.telemetry = lib.modules.importApply ./nixos-module.nix top;
    service.telemetry = lib.modules.importApply ./service-module.nix top;
  };

  perSystem = {pkgs, ...}: {
    packages = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
      idr-telemetry-follow = pkgs.callPackage ./follow {};
    };
  };
}
