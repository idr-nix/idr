top: {lib, ...}: {
  flake.modules.nixos.bridge = lib.modules.importApply ./nixos-module.nix top;
}
