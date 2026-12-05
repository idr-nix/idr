top: {lib, ...}: {
  flake.modules = {
    service.nix-daemon = lib.modules.importApply ./service-module.nix top;
    nixos.nix-daemon = lib.modules.importApply ./nixos-module.nix top;
  };
}
