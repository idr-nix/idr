top: {lib, ...}: {
  flake.modules = {
    nixos.connectivity-server = lib.modules.importApply ./nixos-module.nix top;
    service.connectivity-server = lib.modules.importApply ./service-module.nix top;
  };
}
