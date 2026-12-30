top: {lib, ...}: {
  flake.modules.service.clamav-mirror = lib.modules.importApply ./service-module.nix top;
}
