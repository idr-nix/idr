# The default alerts on Mimir's own metrics.
{unit}: {
  config,
  lib,
  ...
}: let
  inherit (import ../telemetry/promql.nix {inherit lib;}) either eitherRouteAndStatus value;
  own = ''source=${builtins.toJSON unit},endpoint="mimir"'';
  server = "Mimir {{ $labels.source }} on {{ $labels.machine }}";
  defaults = lib.mapAttrsRecursive (_: lib.mkDefault);
  byInstance = "sum by (machine, source)";
  byReason = "sum by (machine, source, reason, exported_reason)";
  reason = value "reason";
  byRoute = "sum by (machine, source, route, exported_route)";
  route = value "route";

  # The HTTP API's queries, below any prometheus_http_prefix, and its pushes.
  # The gRPC requests that they cause between Mimir's components have other
  # names.
  queries = "(.*_)?api_v1_(query|query_range|query_exemplars|series|labels|label_name_values)";
  pushes = "api_v1_push|api_v1_push_influx_write|otlp_v1_metrics";
  matching = pattern: label: ''${label}=~"${pattern}"'';
in {
  _class = "service";
  # A ruler takes a group of one name only if every machine with the source
  # declares it alike, so the rules depend on no setting.
  config.idr.telemetry.alerts = lib.mkIf config.idr.telemetry.collecting {
    idr-mimir.rules = defaults {
      IdrMimirSamplesRejected = {
        # The distributor and the ingester count what each of them discards
        # here, with reasons of their own. Without the tenant, a name that the
        # client can choose.
        expr = "${byReason} (increase(cortex_discarded_samples_total{${own}}[10m])) >= 100";
        for = "15m";
        annotations.summary = ''${server} discarded {{ $value | printf "%.0f" }} samples in 10 minutes (${reason}).'';
      };
      IdrMimirPushesRejected = {
        # An ingester's rejections can stay hidden from clients, as the other
        # replicas accept the write. It counts rejected queries here too.
        expr = ''
          ${byReason} (
            increase(cortex_distributor_instance_rejected_requests_total{${own}}[10m])
            or ${either "reason" (label: ''${label}!="ingester_max_inflight_read_requests"'') (selector: "increase(cortex_ingester_instance_rejected_requests_total{${own},${selector}}[10m])")}
          ) > 0
        '';
        for = "15m";
        annotations.summary = "${server} keeps rejecting pushes, because it has reached a limit of the instance (${reason}).";
      };
      IdrMimirBlockUploadsFailing = {
        expr = "${byInstance} (increase(cortex_ingester_shipper_upload_failures_total{${own}}[15m])) > 0";
        for = "20m";
        annotations.summary = "${server} keeps failing to upload blocks to its object store. They stay on its disk.";
      };
      IdrMimirHeadCompactionsFailing = {
        expr = "${byInstance} (increase(cortex_ingester_tsdb_compactions_failed_total{${own}}[15m])) > 0";
        for = "20m";
        annotations.summary = "${server} keeps failing to write recent samples from its memory to blocks. Its memory and write-ahead log grow.";
      };
      IdrMimirCompactorFailing = {
        # It runs every hour by default, and the next run makes up for a
        # single failure. A shutdown that interrupts a run has another reason.
        expr = "${byInstance} (${either "reason" (label: ''${label}="error"'') (selector: "increase(cortex_compactor_runs_failed_total{${own},${selector}}[3h])")}) >= 2";
        annotations.summary = "The compactor of ${server} failed at least twice in the last 3 hours. Queries slow down and retention can fall behind.";
      };
      IdrMimirWalWritesFailing = {
        expr = "${byInstance} (increase(cortex_ingester_tsdb_wal_writes_failed_total{${own}}[15m])) > 0";
        annotations.summary = "${server} failed to write to its write-ahead log in the last 15 minutes. Its disk may be full or failing.";
      };
      IdrMimirWalCorrupted = let
        corruptions = "cortex_ingester_tsdb_wal_corruptions_total{${own}}";
      in {
        # Mimir finds corruption while it starts, which can be before the
        # first scrape. increase() covers a replay of more than an hour.
        expr = ''
          ${byInstance} (
            ${corruptions} > 0 and on (machine, source) time() - process_start_time_seconds{${own}} < 3600
            or increase(${corruptions}[1h]) > 0
          )
        '';
        annotations.summary = "${server} found corruption in its write-ahead log. Recent samples that it had not written to a block can be missing.";
      };
      IdrMimirReplicasUnhealthy = {
        # A lost replica is unhealthy in the ring of each component.
        expr = "max by (machine, source) (${either "state" (label: ''${label}="Unhealthy"'') (selector: "cortex_ring_members{${own},${selector}}")}) > 0";
        for = "15m";
        annotations.summary = "${server} has seen {{ $value }} unhealthy members in a ring of its cluster for 15 minutes. A replica is down, or left without removing itself from the ring.";
      };
      IdrMimirRequestsFailing = let
        requests = status: "${byRoute} (${eitherRouteAndStatus (matching "${queries}|${pushes}") status (selector: "increase(cortex_request_duration_seconds_count{${own},${selector}}[10m])")})";
        failed = requests ''=~"5.."'';
      in {
        # Client errors count as neither, so that they do not hide failures.
        expr = ''
          ${failed} / ${requests ''=~"[1235].."''} > 0.05
          and ${failed} >= 5
        '';
        for = "15m";
        annotations.summary = "${server} answers {{ $value | humanizePercentage }} of the requests to ${route} with a server error, not counting client errors.";
      };
      IdrMimirQueriesSlow = let
        requests = series: matchers: "${byRoute} (${either "route" (matching queries) (routes: "increase(cortex_request_duration_seconds_${series}{${own},${routes}${matchers}}[15m])")})";
        # Prometheus 3 stores Mimir's le="10" as "10.0".
        fast = requests "bucket" '',le=~"10([.]0)?"'';
        all = requests "count" "";
      in {
        # A query over much data takes long on a healthy server too.
        expr = ''
          1 - ${fast} / ${all} > 0.2
          and ${all} >= 20
        '';
        for = "15m";
        annotations.summary = "${server} takes more than 10 seconds for {{ $value | humanizePercentage }} of the requests to ${route}.";
      };
      # Without the rule group, whose label has the path of its file and the
      # tenant.
      IdrMimirRuleEvaluationsFailing = {
        expr = "${byInstance} (increase(cortex_prometheus_rule_evaluation_failures_total{${own}}[15m])) > 0";
        for = "20m";
        annotations.summary = "The ruler of ${server} keeps failing to evaluate rules. Their alerts may not fire.";
      };
      IdrMimirRuleEvaluationsMissed = {
        expr = "${byInstance} (increase(cortex_prometheus_rule_group_iterations_missed_total{${own}}[15m])) > 0";
        for = "20m";
        annotations.summary = "The ruler of ${server} keeps skipping evaluations, because rule groups take longer than their interval.";
      };
    };
  };
}
