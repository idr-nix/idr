top: {lib, ...}: {
  imports = [./relay/flake-module.nix] ++ top.idr-lib.importApplyAll top [./checks/service.nix];
  flake.modules.service.ntfy = lib.modules.importApply ./service-module.nix top;
}
