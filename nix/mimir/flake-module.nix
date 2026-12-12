top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/evaluation.nix ./checks/replicas.nix];

  flake.modules.service.mimir = lib.modules.importApply ./service-module.nix top;
}
