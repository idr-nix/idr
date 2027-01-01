top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/resources.nix];

  flake.modules.service.livekit-sip-resources = lib.modules.importApply ./service-module.nix top;

  perSystem = {
    pkgs,
    system,
    ...
  }: {
    packages = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
      idr-livekit-sip-prepare = pkgs.callPackage ./prepare.nix {inherit (top.self.packages.${system}) livekit;};
      idr-livekit-sip-resources = pkgs.callPackage ./program {};
    };
  };
}
