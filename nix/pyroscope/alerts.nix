# The default alerts on Pyroscope's own metrics.
{
  unit,
  # The mesh ID of the replicas that elect the metastore's leader among
  # themselves, or null.
  cluster,
}: {
  config,
  lib,
  ...
}: let
  inherit (import ../telemetry/promql.nix {inherit lib;}) either eitherRouteAndStatus value;
  own = ''source=${builtins.toJSON unit},endpoint="pyroscope"'';
  server = "Pyroscope {{ $labels.source }} on {{ $labels.machine }}";
  defaults = lib.mapAttrsRecursive (_: lib.mkDefault);
  byInstance = "sum by (machine, source)";
  byReason = "sum by (machine, source, reason, exported_reason)";
  reason = value "reason";
  byRoute = "sum by (machine, source, route, exported_route)";
  route = value "route";

  # The queries of the HTTP API, also below a path prefix. The gRPC requests
  # that they cause between Pyroscope's components have other names.
  queries = label: ''${label}=~"(.*_)?(pyroscope_(render|render_diff|label_values)|querier_v1_querierservice_.+)"'';
  requests = {
    series,
    statuses,
    range,
    matchers ? "",
  }: "${byRoute} (${eitherRouteAndStatus queries ''=~"${statuses}"'' (selector: "increase(pyroscope_request_duration_seconds_${series}{${own},${selector}${matchers}}[${range}])")})";
in {
  _class = "service";
  config.idr.telemetry = lib.mkIf config.idr.telemetry.collecting {
    labels = lib.optionalAttrs (cluster != null) {idr_pyroscope_cluster = cluster;};
    # A ruler takes a group of one name only if every machine with the source
    # declares it alike. What depends on the settings has its own group.
    alerts =
      {
        idr-pyroscope.rules = defaults {
          IdrPyroscopeProfilesRejected = {
            # Without the tenant, a name that the client can choose, and the
            # profiles that the operator's rules drop on purpose. One profile
            # every 15 seconds makes 40 in 10 minutes.
            expr = "${byReason} (${either "reason" (label: ''${label}!~".*_by_(sampling|relabel)_rules"'') (selector: "increase(pyroscope_discarded_samples_total{${own},${selector}}[10m])")}) >= 20";
            for = "15m";
            annotations.summary = ''${server} rejected {{ $value | printf "%.0f" }} profiles in 10 minutes (${reason}).'';
          };
          IdrPyroscopePushesRejected = {
            expr = "${byReason} (increase(pyroscope_distributor_rejected_requests_total{${own}}[10m])) > 0";
            for = "15m";
            annotations.summary = "${server} keeps rejecting pushes, because it has reached a limit of the instance (${reason}).";
          };
          IdrPyroscopeSegmentWritesFailing = let
            errors = metric: either "status" (label: ''${label}="error"'') (selector: "increase(${metric}{${own},${selector}}[15m])");
          in {
            # The final result of each upload, not of its hedged attempts. Each
            # sum is compared alone, as `or` keeps only the first of equal
            # labels.
            expr = lib.concatMapStringsSep "\nor " (failures: "${byInstance} (${failures}) > 0") [
              (errors "pyroscope_segment_writer_upload_duration_seconds_count")
              (errors "pyroscope_segment_writer_store_metadata_duration_seconds_count")
              "increase(pyroscope_segment_flush_service_head_errors{${own}}[15m])"
            ];
            for = "20m";
            annotations.summary = "${server} keeps failing to write segments of new profiles to its storage or to record them in its metastore. Profiles can be lost or missing from queries.";
          };
          IdrPyroscopeQueriesFailing = let
            count = statuses:
              requests {
                series = "count";
                range = "10m";
                inherit statuses;
              };
            failed = count "5..";
          in {
            # Client errors count as neither, so that they do not hide failures.
            expr = ''
              ${failed} / ${count "[1235].."} > 0.05
              and ${failed} >= 5
            '';
            for = "15m";
            annotations.summary = "${server} answers {{ $value | humanizePercentage }} of the requests to ${route} with a server error, not counting client errors.";
          };
          IdrPyroscopeQueriesSlow = let
            # Only successes, as the alert above tells of queries that time out.
            succeeded = series: matchers:
              requests {
                statuses = "2..";
                range = "15m";
                inherit series matchers;
              };
            # Prometheus 3 stores Pyroscope's le="10" as "10.0".
            fast = succeeded "bucket" '',le=~"10([.]0)?"'';
            all = succeeded "count" "";
          in {
            # A query over many profiles takes long on a healthy server too.
            expr = ''
              1 - ${fast} / ${all} > 0.5
              and ${all} >= 20
            '';
            for = "15m";
            annotations.summary = "${server} takes more than 10 seconds for {{ $value | humanizePercentage }} of the successful requests to ${route}.";
          };
        };
      }
      // lib.optionalAttrs (cluster != null) {
        "idr-pyroscope-metastore-${cluster}".rules = defaults {
          IdrPyroscopeLeaderMissing = {
            # Any replica can lead, under any service name, so no source is
            # selected. Every replica declares this same alert, with the same
            # labels, which Alertmanager takes for one. The range bounds how
            # long the last sample of a machine that died counts, and bridges
            # the minute between two scrapes.
            expr = "absent(${either "state" (label: ''${label}="Leader"'') (selector: ''last_over_time(pyroscope_metastore_raft_state{endpoint="pyroscope",idr_pyroscope_cluster="${cluster}",${selector}}[2m]) == 1'')})";
            for = "5m";
            labels.idr_pyroscope_cluster = cluster;
            annotations.summary = "No replica of the Pyroscope cluster with mesh ID ${cluster} has reported to be the metastore's Raft leader for 5 minutes. Without a leader, writes and queries fail. If they work, the leader's metrics do not arrive.";
          };
        };
      };
  };
}
