top: {lib, ...}: {
  flake.modules.service.niks3 = lib.modules.importApply ./service-module.nix top;
  flake.modules.nixos.niks3-upload = lib.modules.importApply ./uploader-module.nix top;

  imports = top.idr-lib.importApplyAll top [
    ./checks/evaluation.nix
    ./checks/mesh.nix
  ];
}
