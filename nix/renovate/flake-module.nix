top: {lib, ...}: {
  flake.modules.service.renovate = lib.modules.importApply ./service-module.nix top;
}
