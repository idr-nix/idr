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
  idr.reminders.envoy-spiffe-map = {
    description = ''
      Check whether Envoy's SPIFFE validator recovers from a bundle map
      without trust domains.

      Envoy 1.40 refuses such a map, keeps the refused secret for every
      resource that shares its name, and a validator that started on one
      never reads the next, even with a watched directory. Start Envoy
      with `trust_bundles` on a file of `{"trust_domains": {}}` in a
      watched directory, write a map with a domain, and connect with a
      certificate of that domain. Once the connection verifies, remove
      nix/envoy/mesh-bundle.nu with its steps and assertions in
      nix/envoy/mesh-tls.nix, and let `idr.envoy.meshTls.validation` take
      the map alone: its users, as nix/nix-grpc-store/farm.nix, then need
      no key for each resource and no `shared` authority of their peers.
    '';
    lastReviewedAt = 1796601600; # 2026-12-07 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };
}
