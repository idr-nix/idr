top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/evaluation.nix ./checks/replicas.nix];

  flake.modules.service.tempo = lib.modules.importApply ./service-module.nix top;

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
