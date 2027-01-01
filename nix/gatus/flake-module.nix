top: {lib, ...}: {
  imports = [(lib.modules.importApply ./guard/flake-module.nix top)] ++ top.idr-lib.importApplyAll top [./checks/service.nix];
  flake.modules.service = {
    gatus = lib.modules.importApply ./service-module.nix top;
    gatus-endpoints = lib.modules.importApply ./endpoints.nix top;
  };
}
