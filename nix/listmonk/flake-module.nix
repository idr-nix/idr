top: {lib, ...}: {
  imports = [./provision/flake-module.nix] ++ top.idr-lib.importApplyAll top [./checks/service.nix];
  flake.modules.service.listmonk = lib.modules.importApply ./service-module.nix top;
}
