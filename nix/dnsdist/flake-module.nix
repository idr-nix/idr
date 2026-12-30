top: {lib, ...}: {
  flake.modules.service.dnsdist = lib.modules.importApply ./service-module.nix top;
}
