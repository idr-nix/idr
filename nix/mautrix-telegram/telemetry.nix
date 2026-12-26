_: {
  config,
  lib,
  ...
}: let
  unit = builtins.toJSON config.systemd.unitName;
  bridge = "The Telegram bridge {{ $labels.source }} on {{ $labels.machine }}";
  logged = filter: window: "sum by (machine, source) (count_over_time({source=${unit}} ${filter} [${window}]))";
in {
  _class = "service";
  key = toString ./telemetry.nix;

  # The bridge has no metrics of its own.
  config.idr.telemetry.alerts = {
    idr-mautrix-telegram.rules = lib.mkIf (config.idr.mesh.healthChecks ? ready) {
      # Only the active instance of a singleton runs its checks.
      IdrMautrixTelegramNotReady = {
        expr = lib.mkDefault ''idr_mesh_workload_active{source="idr-mesh",workload=${unit}} == 1 and on (machine) idr_mesh_readiness_check_pass{source="idr-mesh",workload=${unit},check="ready"} == 0'';
        for = lib.mkDefault "5m";
        annotations.summary = lib.mkDefault "The Telegram bridge {{ $labels.workload }} runs on {{ $labels.machine }} but has not connected to its homeserver.";
      };
    };
    idr-mautrix-telegram-logs = {
      language = "logql";
      rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
        IdrMautrixTelegramHomeserverConnection = {
          expr = "${logged ''|~ "Failed to connect to homeserver|Homeserver -> appservice connection is not working|as_token was (not )?accepted"'' "5m"} > 0";
          for = "5m";
          annotations.summary = "${bridge} cannot connect to its homeserver, or the homeserver cannot reach the bridge. Check the registration and both addresses.";
        };
        # Logged for each failed attempt after the first, which are up to
        # about two minutes apart.
        IdrMautrixTelegramDisconnected = {
          expr = "${logged ''|= "client is dead, not sending transient disconnect"'' "10m"} >= 3";
          for = "5m";
          annotations.summary = "${bridge} cannot connect to Telegram. Check its proxy and route.";
        };
      };
    };
  };
}
