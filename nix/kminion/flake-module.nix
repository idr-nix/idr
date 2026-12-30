top: {lib, ...}: {
  flake.modules.service.kminion = lib.modules.importApply ./service-module.nix top;
}
