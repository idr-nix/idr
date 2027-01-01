top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.service.kubernetes-api-network = lib.modules.importApply ./service-module.nix top;
}
