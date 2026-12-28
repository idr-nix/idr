top: {lib, ...}: {
  imports = [./provision/flake-module.nix];
  flake.modules.service.listmonk = lib.modules.importApply ./service-module.nix top;
}
