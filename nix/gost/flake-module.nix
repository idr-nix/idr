top: {lib, ...}: {
  flake.modules.service.gost = lib.modules.importApply ./service-module.nix top;
}
