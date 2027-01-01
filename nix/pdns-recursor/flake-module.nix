top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/service.nix];

  flake.modules.service.pdns-recursor = lib.modules.importApply ./service-module.nix top;
}
