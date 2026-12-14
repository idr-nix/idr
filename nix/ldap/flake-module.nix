top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.service.ldap = lib.modules.importApply ./service-module.nix top;
}
