{
  grafanaPlugins,
  lib,
}:
grafanaPlugins.grafanaPlugin {
  pname = "grafana-pyroscope-datasource";
  # sources.json is written by update.nu.
  inherit (lib.importJSON ./sources.json) version packages;
  meta = {
    description = "Grafana data source for Grafana Pyroscope";
    license = lib.licenses.agpl3Only;
  };
}
