top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/server.nix];

  flake.modules = {
    nixos.connectivity-server = lib.modules.importApply ./nixos-module.nix top;
    service.connectivity-server = lib.modules.importApply ./service-module.nix top;
  };
}
