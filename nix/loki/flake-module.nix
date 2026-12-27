top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/evaluation.nix ./checks/replicas.nix];

  flake.modules.service.loki = lib.modules.importApply ./service-module.nix top;

  perSystem = {pkgs, ...}: {
    packages = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
      idr-loki = pkgs.callPackage ./admin.nix {};
    };

    idr.packages.grafana-loki-mesh = {
      package = pkgs.callPackage ./package.nix {};
      update = pkgs.writers.writeNu "update-grafana-loki-mesh" ''
        ^${lib.getExe pkgs.nix-update} --flake grafana-loki-mesh --override-filename nix/loki/package.nix
      '';
    };
  };

  idr.reminders.loki-alertmanager-discovery = {
    description = ''
      Check whether Loki's ruler can discover Alertmanagers from AAAA
      records. Use its native settings once it can, and remove the
      grafana-loki-mesh package and alertmanager-discovery.patch.
    '';
    lastReviewedAt = 1796860800; # 2026-12-10 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };

  idr.reminders.loki-deletion-log = {
    description = ''
      Check whether Grafana Loki, with the defaults of nix/loki (retention
      on, limits_config.deletion_mode = "disabled", a tsdb schema period),
      still logs "deletion is not available for this tenant" for each part
      of a range query over a day. Once it does not, remove
      LogFilterPatterns from nix/loki/service-module.nix.
    '';
    lastReviewedAt = 1796860800; # 2026-12-10 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };
}
