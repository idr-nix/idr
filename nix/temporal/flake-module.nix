top: {lib, ...}: {
  imports = [./provision/flake-module.nix] ++ top.idr-lib.importApplyAll top [./checks/oidc.nix ./checks/service.nix];
  flake.modules.service = {
    temporal = lib.modules.importApply ./service-module.nix top;
    temporal-ui = lib.modules.importApply ./ui.nix top;
  };
}
