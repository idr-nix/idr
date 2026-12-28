top: {lib, ...}: {
  flake.modules.service.jellyfin = lib.modules.importApply ./service-module.nix top;
}
