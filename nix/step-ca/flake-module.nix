top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/ca.nix];

  flake.modules.service.step-ca = lib.modules.importApply ./service-module.nix top;
  flake.modules.service.certificates = lib.modules.importApply ./client/service-module.nix top;
  flake.modules.nixos.certificates = lib.modules.importApply ./client/nixos-module.nix top;
}
