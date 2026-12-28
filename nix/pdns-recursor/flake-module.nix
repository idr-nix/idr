top: {lib, ...}: {
  flake.modules.service.pdns-recursor = lib.modules.importApply ./service-module.nix top;
}
