top: {lib, ...}: {
  imports = [./client/flake-module.nix] ++ top.idr-lib.importApplyAll top [./checks/service.nix];
  flake.modules.service.vaultwarden = lib.modules.importApply ./service-module.nix top;
  flake.modules.service.vaultwarden-organizations = lib.modules.importApply ./organizations.nix top;
  flake.modules.service.vaultwarden-publications = lib.modules.importApply ./publications.nix top;
}
