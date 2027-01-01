top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/service.nix];

  flake.modules.service.clamav = lib.modules.importApply ./service-module.nix top;
}
