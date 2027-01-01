top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.service = {
    nginx = lib.modules.importApply ./service-module.nix top;
    nginx-gateways = lib.modules.importApply ./gateways.nix top;
  };
}
