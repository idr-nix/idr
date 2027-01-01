top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/cluster.nix ./checks/rotation.nix ./checks/standalone.nix];

  flake.modules.service.livekit = lib.modules.importApply ./service-module.nix top;

  perSystem = {pkgs, ...}: {
    idr.packages.livekit = {
      package = pkgs.callPackage ./package.nix {};
      update = pkgs.writers.writeNu "update-livekit" ''
        exec ${lib.getExe pkgs.nix-update} --flake livekit --override-filename nix/livekit/package.nix
      '';
    };
    packages = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
      idr-livekit-keys = pkgs.callPackage ./keys {};
    };
  };

  idr.reminders.livekit-package = {
    description = ''
      Check whether nixpkgs' livekit signs refreshed tokens with the join
      token's API key (https://github.com/livekit/livekit/pull/5088).
      Once it does, use pkgs.livekit, remove nix/livekit/package.nix and
      idr.packages.livekit, and run the LiveKit checks.
    '';
    lastReviewedAt = 1798243200; # 2026-12-26 UTC
    reviewIntervalSec = 30 * 24 * 60 * 60;
  };

  idr.reminders.livekit-url-logs = {
    description = ''
      Check a LiveKit release with a signed Ingress source, Egress web
      source and custom template, both with and without a worker. Once
      PSRPC timeout warnings and Twirp API logs omit URL credentials and
      stream keys, remove the corresponding component_levels defaults
      and LogFilterPatterns from nix/livekit/service-module.nix. Run
      livekit-ingress and livekit-egress-web.
    '';
    lastReviewedAt = 1798243200; # 2026-12-26 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };
}
