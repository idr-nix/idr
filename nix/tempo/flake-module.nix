top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/evaluation.nix ./checks/replicas.nix];

  flake.modules.service.tempo = lib.modules.importApply ./service-module.nix top;

  perSystem = {pkgs, ...}: {
    packages = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
      idr-tempo = pkgs.callPackage ./admin.nix {};
    };
  };

  idr.reminders.tempo-kafka = {
    description = ''
      Check whether Tempo live stores recover when Kafka grants group
      access after startup and whether an isolated block builder cancels
      its current cycle on shutdown. Run tempo-replicas without the
      corresponding patch in service-module.nix. Remove live-store-start.patch
      or block-builder-shutdown.patch when it passes, and the package
      override when both are gone.
    '';
    lastReviewedAt = 1798243200; # 2026-12-26 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };

  idr.reminders.tempo-stop-timeout = {
    description = ''
      Check whether Tempo's query-frontend and querier stop within seconds of
      SIGTERM: Tempo 3.1.1 waits on its blocklist poller, so systemd kills
      them after the TimeoutStopSec of 5s in nix/tempo/replicas.nix.

      Remove both TimeoutStopSec overrides once it does, and run
      tempo-replicas.
    '';
    lastReviewedAt = 1796947200; # 2026-12-11 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };
}
