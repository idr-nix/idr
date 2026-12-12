top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/evaluation.nix ./checks/replicas.nix];

  flake.modules.service.alertmanager = lib.modules.importApply ./service-module.nix top;
}
