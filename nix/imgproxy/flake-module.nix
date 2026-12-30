top: {lib, ...}: {
  flake.modules.service.imgproxy = lib.modules.importApply ./service-module.nix top;
}
