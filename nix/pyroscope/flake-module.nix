top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/evaluation.nix ./checks/replicas.nix];

  flake.modules.service.pyroscope = lib.modules.importApply ./service-module.nix top;

  perSystem = {pkgs, ...}: {
    idr.packages.pyroscope-mesh = {
      package = pkgs.callPackage ./package.nix {};
      update = pkgs.writers.writeNu "update-pyroscope-mesh" ''
        ^${lib.getExe pkgs.nix-update} --flake pyroscope-mesh --override-filename nix/pyroscope/package.nix
      '';
    };
  };

  idr.reminders.pyroscope-grpc-shutdown = {
    description = ''
      Check whether Pyroscope exits on SIGTERM while a gRPC call is pending
      that never ends by itself: a health watch, or a Raft ReadIndex whose
      VerifyLeader future Raft's shutdown leaves unanswered
      (pkg/metastore/raftnode/node_read.go). When the nixpkgs package does,
      remove grpc-shutdown.patch and pyroscope-mesh and make both modes use
      pkgs.pyroscope.
    '';
    lastReviewedAt = 1796860800; # 2026-12-10 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };
}
