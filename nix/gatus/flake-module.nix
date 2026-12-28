top: {lib, ...}: {
  imports = [(lib.modules.importApply ./guard/flake-module.nix top)];
  flake.modules.service = {
    gatus = lib.modules.importApply ./service-module.nix top;
    gatus-endpoints = lib.modules.importApply ./endpoints.nix top;
  };
}
