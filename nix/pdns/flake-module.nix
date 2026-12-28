top: {lib, ...}: {
  imports = [./provision/flake-module.nix];
  flake.modules.service = {
    pdns = lib.modules.importApply ./service-module.nix top;
    dns-records = lib.modules.importApply ./records.nix top;
  };
}
