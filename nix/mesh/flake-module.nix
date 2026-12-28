top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [
    ./checks/access.nix
    ./checks/connectivity.nix
    ./checks/cut-short.nix
    ./checks/isolation.nix
    ./checks/link.nix
    ./checks/lifecycle.nix
    ./checks/psk.nix
    ./checks/publish.nix
    ./checks/physical.nix
    ./checks/live-migration.nix
    ./checks/readiness-protocols.nix
    ./checks/rolling.nix
    ./checks/rolling-window.nix
    ./checks/singleton.nix
    ./checks/transport.nix
  ];

  idr.reminders.mesh-switch-no-wait = {
    description = ''
      Check whether nixpkgs' switch-to-configuration can submit selected
      start and restart jobs without waiting for them or counting their
      failed and auto-restarting units against the switch. Once it can,
      use its interface in the mesh deployment plan, remove
      switch-no-wait.patch and the builder override in rolling.nix,
      and run mesh-rolling-window.
    '';
    lastReviewedAt = 1798243200; # 2026-12-26 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };

  idr.reminders.mesh-readiness-legacy-reports = {
    description = ''
      Remove the Legacy writer of readiness reports from
      nix/haskell/idr-common/src/IDR/Common/Readiness.hs, which reads a
      report that the workload's user owns, once the deployments of every
      project have restarted their health-checked workloads with a launcher
      that writes through OpenFile=. Until those restart, their launchers
      write into the workload's own runtime directory.
    '';
    lastReviewedAt = 1796947200; # 2026-12-11 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };

  flake.modules = {
    nixos.mesh = lib.modules.importApply ./nixos-module.nix top;
    service.mesh = {
      _class = "service";
      imports = [(lib.modules.importApply ./service-module.nix top)];
      idr.mesh.enable = lib.mkDefault true;
    };
  };

  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      packages = {
        idr-mesh = pkgs.callPackage ./. {};
        idr-mesh-ca = pkgs.callPackage ./ca {};
        idr-mesh-declaration = pkgs.callPackage ./declaration {};
        idr-mesh-readiness = pkgs.callPackage ./readiness {};
      };
    };
}
