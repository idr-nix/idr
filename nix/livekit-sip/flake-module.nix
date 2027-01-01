top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/bridge.nix];

  flake.modules.service.livekit-sip = lib.modules.importApply ./service-module.nix top;

  perSystem = {pkgs, ...}: {
    idr.packages.livekit-sip.package = pkgs.callPackage ./package.nix {};
  };
}
