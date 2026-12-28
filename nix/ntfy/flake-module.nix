top: {lib, ...}: {
  imports = [./relay/flake-module.nix];
  flake.modules.service.ntfy = lib.modules.importApply ./service-module.nix top;
}
