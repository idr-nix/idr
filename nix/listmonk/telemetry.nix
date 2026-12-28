_: {
  config,
  lib,
  ...
}: let
  inherit (config.idr.listmonk) provision;
  unit = builtins.toJSON config.systemd.unitName;
  server = "listmonk {{ $labels.source }} on {{ $labels.machine }}";
  # listmonk has no Prometheus endpoint. Keep subjects and recipients in
  # the journal, out of the alert labels and notifications.
  logged = pattern: ''sum by (machine, source) (count_over_time({source=${unit},job="journal"} |~ "${pattern}" [5m]))'';
  files = ''source=${unit},endpoint="files"'';
  active = expr:
    if config.idr.mesh.singleton.enable
    then ''(${expr}) unless on (machine) idr_mesh_workload_active{source="idr-mesh",workload=${unit}} == 0''
    else expr;
in {
  _class = "service";
  key = toString ./telemetry.nix;
  config.idr.telemetry.alerts = lib.mkIf config.idr.telemetry.collecting {
    idr-listmonk-logs = {
      language = "logql";
      rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
        IdrListmonkCampaignPaused = {
          expr = ''${logged "error count exceeded [0-9]+[.] pausing campaign "} > 0'';
          annotations.summary = "${server} paused a campaign after too many send errors.";
        };
        IdrListmonkDeliveryErrors = {
          expr = ''${logged "error sending (message|opt-in e-mail)|error rendering message|message push timed out"} >= 5'';
          annotations.summary = "${server} logged at least five message errors in five minutes. Check templates, queues and delivery settings.";
        };
        IdrListmonkCampaignFailed = {
          # A poll racing a settings reload can hit the old database handle once.
          expr = ''${logged "error (fetching|processing|updating|finishing) campaign"} >= 3'';
          annotations.summary = "${server} repeatedly failed to process campaigns or record their progress.";
        };
        IdrListmonkRepeatedFailure = {
          expr = ''${logged ": Failed with result "} >= 3'';
          annotations.summary = "Units of ${server} failed at least three times in five minutes.";
        };
      };
    };
    idr-listmonk.rules = lib.mkIf (provision != null) (lib.mapAttrsRecursive (_: lib.mkDefault) {
      IdrListmonkProvisionFailed = {
        expr = active ''
          up{${files}} unless on (machine, source) (
            idr_listmonk_provision_failed{${files}} == 0
            and time() - idr_listmonk_provision_last_success_timestamp_seconds{${files}} < ${toString (2 * provision.interval + 60)}
          )
        '';
        for = "2m";
        annotations.summary = "${server} cannot apply its declarations or has stopped reporting successful checks.";
      };
      IdrListmonkProvisionSlow = {
        expr = active "idr_listmonk_provision_duration_seconds{${files}} > 30 or rate(idr_listmonk_provision_cpu_seconds_total{${files}}[15m]) > 0.2";
        annotations.summary = "${server} takes over 30 seconds or a fifth of a CPU to reconcile declarations.";
      };
    });
  };
}
