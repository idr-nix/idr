top: {lib, ...}: {
  flake.modules.service.clamav = lib.modules.importApply ./service-module.nix top;
}
