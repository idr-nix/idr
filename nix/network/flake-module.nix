top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;
  idr.reminders.network-root-link = {
    description = ''
      When all machines have switched away from physical.rootLink, remove
      retireLegacy in IDR.Network.Link, the idr-network-hosts rollback
      unit and release-hosts command, and the migration in mesh-physical.
    '';
    lastReviewedAt = 1797120000; # 2026-12-13 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };
  idr.reminders.network-high-port = {
    description = ''
      Check whether iproute2 and the supported Linux kernels accept port
      65535 in ip rule sport and dport ranges. When they do, remove the
      lower-port exclusion and goto from IDR.Network.Routing and run
      network-links, envoy-forward-proxy and coturn-gateway.
    '';
    lastReviewedAt = 1797120000; # 2026-12-13 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };
  flake.modules.nixos.network = lib.modules.importApply ./nixos-module.nix top;
  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      idr.packages.idr-network = {
        package = pkgs.callPackage ./. {};
        # The source lives here. Regenerate the Nix dependencies from Cabal.
        update = pkgs.writers.writeNu "update-idr-network" ''
          cd nix/network
          let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
          $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
        '';
      };
    };
}
