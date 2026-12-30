top: {lib, ...}: {
  flake.modules.service.mta-sts = lib.modules.importApply ./service-module.nix top;
}
