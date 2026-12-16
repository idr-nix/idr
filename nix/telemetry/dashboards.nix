# The machine's dashboards, checked while the machine is built: their format,
# and that each refers to its inputs and to no other data source. Grafana's
# machine validates them fully, with Grafana itself. One derivation depends
# on the dashboards alone, so machines that declare the same ones share it.
{
  plan,
  top,
}: {
  lib,
  pkgs,
  ...
}: let
  # It runs where the machine is built.
  provision = lib.getExe top.self.packages.${pkgs.stdenv.buildPlatform.system}.idr-grafana-provision;
  declared = lib.concatLists (lib.mapAttrsToList (source: dashboards:
    lib.mapAttrsToList (name: dashboard: {
      name = "${source}/${name}";
      inherit (dashboard) file;
      inputs = lib.attrNames dashboard.inputs;
      constants = lib.optional (dashboard.sourceVariable != null) dashboard.sourceVariable;
    })
    dashboards)
  plan.dashboards);
in {
  config = lib.mkIf (plan.collecting && declared != []) {
    system.checks = [
      (pkgs.runCommand "idr-telemetry-dashboards" {} ''
        ${provision} check ${pkgs.writeText "idr-telemetry-dashboards.json" (builtins.toJSON declared)}
        touch $out
      '')
    ];
  };
}
