top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/evaluation.nix ./checks/replicas.nix];

  flake.modules.service.grafana = lib.modules.importApply ./service-module.nix top;

  perSystem = {pkgs, ...}: {
    packages = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
      idr-grafana-provision = pkgs.callPackage ./provisioner {};
    };
    idr.packages.grafana-pyroscope-datasource = {
      package = pkgs.callPackage ./pyroscope-datasource/package.nix {};
      update = pkgs.writers.writeNu "update-grafana-pyroscope-datasource" ("const grafana_version = ${builtins.toJSON pkgs.grafana.version}\n" + builtins.readFile ./pyroscope-datasource/update.nu);
    };
  };

  idr.reminders.grafana-pyroscope-datasource = {
    description = ''
      Check whether nixpkgs packages Grafana's Pyroscope data source.

      In the NixOS release nixpkgs follows, look for
      grafanaPlugins.grafana-pyroscope-datasource. If it is there, use it in
      nix/grafana/service-module.nix and remove nix/grafana/pyroscope-datasource
      with its idr.packages entry.
    '';
    lastReviewedAt = 1796881088; # 2026-12-10 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };
}
