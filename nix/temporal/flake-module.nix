top: {lib, ...}: {
  imports = [./provision/flake-module.nix];
  flake.modules.service = {
    temporal = lib.modules.importApply ./service-module.nix top;
    temporal-ui = lib.modules.importApply ./ui.nix top;
  };
}
