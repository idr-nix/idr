top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.nixos.ldap = lib.modules.importApply ./nixos-module.nix top;
}
