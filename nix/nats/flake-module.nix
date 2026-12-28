top: {lib, ...}: {
  imports = [./provision/flake-module.nix];
  flake.modules.service.nats = lib.modules.importApply ./service-module.nix top;
}
