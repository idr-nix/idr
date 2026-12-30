top: {lib, ...}: {
  flake.modules.service.memcached = lib.modules.importApply ./service-module.nix top;
}
