top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/ca.nix];

  flake.modules.service.step-ca = lib.modules.importApply ./service-module.nix top;
}
