_: {
  config,
  lib,
  ...
}: let
  unit = builtins.toJSON config.systemd.unitName;
  server = "Vaultwarden {{ $labels.source }} on {{ $labels.machine }}";
  # Vaultwarden has no Prometheus endpoint. Its messages name people and their
  # addresses, which stay in the journal.
  during = window: pattern: ''sum by (machine, source) (count_over_time({source=${unit},job="journal"} |~ "${pattern}" [${window}]))'';
  logged = during "5m";
in {
  _class = "service";
  key = toString ./telemetry.nix;
  config.idr.telemetry.alerts = lib.mkIf config.idr.telemetry.collecting {
    idr-vaultwarden-logs = {
      language = "logql";
      rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
        IdrVaultwardenPanic = {
          expr = ''${logged "thread '[^']*' panicked at"} > 0'';
          annotations.summary = "${server} panicked while handling a request or a scheduled job.";
        };
        IdrVaultwardenDatabaseErrors = {
          # The pool logs each of its attempts. A failover of the database ends them.
          expr = ''${during "1m" "Can't connect to database|Timeout waiting for database connection|[[]r2d2[]][[]ERROR[]]"} >= 3'';
          for = "3m";
          annotations.summary = "${server} cannot reach its database. People see failed sign-ins until it can.";
        };
        IdrVaultwardenSignInFailures = {
          expr = ''${logged "(password|access code) is incorrect|Incorrect client_secret|Invalid admin token|Invalid TOTP code"} >= 20'';
          annotations.summary = "${server} refused at least 20 sign-ins in five minutes. Check the journal for the accounts and addresses.";
        };
        IdrVaultwardenProviderErrors = {
          expr = ''${logged "Failed to discover OpenID provider|Failed to contact token endpoint|Request to user_info endpoint failed"} >= 3'';
          annotations.summary = "${server} cannot sign people in through its OpenID Connect provider.";
        };
        IdrVaultwardenRepeatedFailure = {
          expr = ''${logged ": Failed with result "} >= 3'';
          annotations.summary = "${server} failed at least three times in five minutes.";
        };
      };
    };
  };
}
