# The default alerts on Grafana's own metrics.
{unit}: {
  config,
  lib,
  ...
}: let
  inherit (import ../telemetry/promql.nix {inherit lib;}) either value;
  inherit (config.idr) telemetry;
  own = ''source=${builtins.toJSON unit},endpoint="grafana"'';
  server = "Grafana {{ $labels.source }} on {{ $labels.machine }}";
  defaults = lib.mapAttrsRecursive (_: lib.mkDefault);
  byInstance = "sum by (machine, source)";
  byPlugin = "sum by (machine, source, plugin_id, exported_plugin_id)";
  # Grafana reports a request's route with placeholders in place of its
  # parameters, such as /d/:uid/:slug.
  byHandler = "sum by (machine, source, handler, exported_handler)";
  handler = value "handler";

  requests = {
    series ? "count",
    handlers,
    statuses,
    range,
    matchers ? "",
  }: "${byHandler} (${either "handler" (label: "${label}${handlers}") (selected:
      either "status_code" (label: ''${label}=~"${statuses}"'') (status: "increase(grafana_http_request_duration_seconds_${series}{${own},${selected},${status}${matchers}}[${range}])"))})";

  # Queries, dashboard pages and the API under /api that loads a dashboard.
  # Grafana reports all of its resource APIs as the one handler /apis/*, which
  # includes watches that stay open for long.
  dashboards = lib.concatStringsSep "|" [
    "/api/ds/query"
    "/d(-solo)?/.+"
    "/api/dashboards/.+"
  ];
  # Probes, scrapes and Grafana Live's streams.
  background = "/api/health|/healthz|/metrics|/api/live/.*";
in {
  _class = "service";
  # A ruler takes a group of one name only if every machine with the source
  # declares it alike, so the rules depend on no setting.
  config.idr.telemetry.alerts = lib.mkIf (telemetry.collecting && telemetry.metrics ? grafana) {
    idr-grafana.rules = defaults {
      IdrGrafanaDatasourceQueriesFailing = let
        # The collector's own endpoint label displaces Grafana's. Cancelled
        # queries count as neither.
        queries = statuses: "${byPlugin} (${either "status" (label: ''${label}=~"${statuses}"'') (status: ''increase(grafana_plugin_request_total{${own},exported_endpoint="queryData",${status}}[15m])'')})";
        failed = queries "error";
      in {
        # A query with a mistake in it fails too, while someone edits it.
        expr = ''
          ${failed} / ${queries "ok|error"} > 0.1
          and ${failed} >= 10
        '';
        for = "15m";
        annotations.summary = "{{ $value | humanizePercentage }} of the queries of ${server} to data sources of type ${value "plugin_id"} fail. A data source may be unreachable, or refuse the queries.";
      };
      IdrGrafanaDashboardsSlow = let
        # Only successes, as the other alerts tell of requests that fail.
        succeeded = series: matchers:
          requests {
            handlers = ''=~"${dashboards}"'';
            statuses = "2..";
            range = "15m";
            inherit series matchers;
          };
        # Prometheus 3 stores Grafana's le="10" as "10.0".
        fast = succeeded "bucket" '',le=~"10([.]0)?"'';
        all = succeeded "count" "";
      in {
        # A query over much data takes long on a healthy server too.
        expr = ''
          1 - ${fast} / ${all} > 0.2
          and ${all} >= 20
        '';
        for = "15m";
        annotations.summary = "${server} takes more than 10 seconds for {{ $value | humanizePercentage }} of the successful requests to ${handler}.";
      };
      IdrGrafanaRequestsFailing = let
        count = statuses:
          requests {
            handlers = ''!~"${background}"'';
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
        annotations.summary = "${server} answers {{ $value | humanizePercentage }} of the requests to ${handler} with a server error, not counting client errors.";
      };
      # Both without the organization and the rule's name. The range is shorter
      # than the wait, so that only repeated events count.
      IdrGrafanaRuleEvaluationsFailing = {
        expr = "${byInstance} (increase(grafana_alerting_rule_evaluation_failures_total{${own}}[15m])) > 0";
        for = "20m";
        annotations.summary = "${server} keeps failing to evaluate the alert rules that it manages. Their alerts may not fire.";
      };
      IdrGrafanaRuleEvaluationsMissed = {
        expr = "${byInstance} (increase(grafana_alerting_schedule_rule_evaluations_missed_total{${own}}[15m])) > 0";
        for = "20m";
        annotations.summary = "${server} keeps skipping scheduled evaluations of the alert rules that it manages. Rules may take longer than their interval, or Grafana may be overloaded.";
      };
    };
  };
}
