top: {lib, ...}: {
  imports = [./provision/flake-module.nix] ++ top.idr-lib.importApplyAll top [./checks/service.nix];
  flake.modules.service = {
    pdns = lib.modules.importApply ./service-module.nix top;
    dns-records = lib.modules.importApply ./records.nix top;
  };
}
