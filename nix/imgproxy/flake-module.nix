top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/service.nix];

  flake.modules.service.imgproxy = lib.modules.importApply ./service-module.nix top;
}
