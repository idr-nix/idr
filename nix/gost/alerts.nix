{
  config,
  lib,
  ...
}: let
  unit = builtins.toJSON config.systemd.unitName;
  own = ''source=${unit},endpoint="gost"'';
  adapter = "GOST {{ $labels.source }} on {{ $labels.machine }}";
  defaults = lib.mapAttrsRecursive (_: lib.mkDefault);
  increase = metric: "sum by (machine, source) (increase(${metric}{${own}}[10m]))";
  # Absent until the first failure, which increase() therefore does not count.
  # gost_service_handler_errors_total also counts destinations the proxy denies.
  failed = increase "gost_chain_errors_total";
  # Counts successful TCP dials only, whatever the proxy then answers.
  dialed = increase "gost_chain_node_connect_duration_seconds_count";
  dialSeconds = increase "gost_chain_node_connect_duration_seconds_sum";
in {
  _class = "service";
  # The alerts on the proxy wait longer than their ranges of ten minutes, as a
  # short burst, such as during a restart or a rollout of credentials, stays in
  # the range after recovery.
  config.idr.telemetry.alerts = lib.mkIf config.idr.telemetry.collecting {
    idr-gost.rules = defaults {
      IdrGostProxyUnreachable = {
        # Over a tenth of all attempts, also when none succeeded and `dialed` is absent.
        expr = "${failed} >= 5 unless 9 * ${failed} <= ${dialed}";
        for = "15m";
        annotations.summary = "${adapter} fails to connect to its upstream proxy in over 10% of attempts. Check that the proxy runs and is reachable from this machine.";
      };
      IdrGostProxySlow = {
        expr = "${dialSeconds} > ${dialed} and ${dialed} >= 5";
        for = "15m";
        annotations.summary = "${adapter} takes over one second on average to open a TCP connection to its upstream proxy. Check the network path and the proxy's load.";
      };
      IdrGostFileDescriptorsHigh = {
        expr = "max by (machine, source) (process_open_fds{${own}} / (process_max_fds{${own}} > 0)) > 0.85";
        for = "15m";
        annotations.summary = "${adapter} uses over 85% of its file descriptors. Without free ones, it cannot accept connections. Check its open connections and LimitNOFILE.";
      };
    };
    idr-gost-logs = {
      language = "logql";
      rules = defaults {
        IdrGostProxyAuthenticationFailing = {
          # GOST logs each rejection as a handler and as a service event. The
          # line filters do not depend on labels that an operator may also set.
          expr = ''sum by (machine, source) (count_over_time({source=${unit},job="journal"} |= `"kind":"service"` |~ `"msg":"407[ "]` | json | __error__="" [10m])) >= 3'';
          for = "15m";
          annotations.summary = "The upstream proxy of ${adapter} rejects its credentials. Check idr.gost.connector.auth and the accounts of the proxy.";
        };
      };
    };
  };
}
