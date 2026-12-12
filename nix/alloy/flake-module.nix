top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/evaluation.nix ./checks/monitoring.nix];

  # Not in idr.packages: its version follows nixpkgs' grafana-alloy.
  perSystem = {pkgs, ...}: let
    beyla = pkgs.callPackage ./beyla-package.nix {};
  in {
    packages = lib.optionalAttrs (lib.meta.availableOn pkgs.stdenv.hostPlatform beyla) {inherit beyla;};
  };

  flake.modules = {
    nixos.alloy = lib.modules.importApply ./nixos-module.nix top;
    service.alloy = lib.modules.importApply ./service-module.nix top;
  };

  idr.reminders.alloy-stability = {
    description = ''
      Check whether Grafana Alloy's otelcol.storage.file, the queue of traces
      and of logs pushed with OTLP, has become generally available, and make
      "generally-available" the default of idr.alloy.stabilityLevel in
      nix/alloy/service-module.nix once it has: "public-preview" lets every
      component of that stability load.
    '';
    lastReviewedAt = 1796860800; # 2026-12-10 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };

  idr.reminders.alloy-honor-metadata = {
    description = ''
      Check the stability and reload behaviour of prometheus.scrape's
      honor_metadata in Alloy. When the default stability level permits it,
      remove the keepMetricTypes stability assertion and update the option
      descriptions and example. When a reload applies a changed
      honor_metadata to existing scrapes, remove its restart trigger in
      nix/alloy/service-module.nix. Alloy 1.22 checks the stability in
      scrape.go and retains the old value on reload.
    '';
    lastReviewedAt = 1796860800; # 2026-12-10 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };

  idr.reminders.alloy-beyla = {
    description = ''
      Check whether nixpkgs packages Grafana Beyla, and whether Grafana
      Alloy's prometheus.enrich has become generally available.

      nix/alloy/beyla-package.nix takes the release that nixpkgs'
      grafana-alloy embeds, from its beyla.json. Once nixpkgs has a beyla
      package, make it the default of idr.alloy.beyla.package in
      nix/alloy/service-module.nix, and remove beyla-package.nix with its
      entry in packages in nix/alloy/flake-module.nix. Once
      prometheus.enrich is generally available, remove the assertion in
      nix/alloy/service-module.nix that Beyla's metrics need
      idr.alloy.stabilityLevel = "public-preview".
    '';
    lastReviewedAt = 1796947200; # 2026-12-11 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };

  idr.reminders.alloy-basic-auth = {
    description = ''
      Check whether Grafana Alloy's otelcol.auth.basic builds with only a
      client_auth block, and remove the `htpasswd = block {file =
      "/dev/null";}` of the component in nix/alloy/graph.nix once it does.
      Alloy 1.22 builds the server half too, which fails without a source
      of htpasswd users (the FIXME in internal/component/otelcol/auth/auth.go
      names https://github.com/grafana/alloy/issues/5793).
    '';
    lastReviewedAt = 1796860800; # 2026-12-10 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };
}
