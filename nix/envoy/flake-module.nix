top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/coraza.nix ./checks/egress.nix ./checks/evaluation.nix ./checks/forward-proxy.nix ./checks/ingress.nix];

  flake.modules.service = {
    envoy = lib.modules.importApply ./service-module.nix top;
    envoy-gateways = lib.modules.importApply ./gateways.nix top;
  };

  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      packages.envoy = pkgs.envoy-bin;
      packages.idr-envoy-supervisor = pkgs.callPackage ./supervisor {};
    };

  idr.reminders.envoy-source = {
    description = ''
      Check whether nixpkgs' envoy, built from source, can replace the binary
      Envoy package.

      In the NixOS release nixpkgs follows, check envoy. If that Envoy release
      stays supported until the NixOS release's end of life
      (https://github.com/envoyproxy/envoy/blob/main/RELEASES.md), use envoy
      instead of the binary package.
    '';
    lastReviewedAt = 1796256000; # 2026-12-03 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };
}
