# Tests of the alerts on Grafana's own metrics, as a module of its service.
# promtool runs them while a machine with a collector is built.
{
  config,
  lib,
  ...
}: let
  promql = import ../../telemetry/checks/promql.nix {inherit lib;};
  inherit (promql) sample relabelled;
  unit = config.systemd.unitName;
  identity = {
    source = unit;
    machine = "m1";
  };
  scenario = promql.scenario (identity
    // {
      endpoint = "grafana";
      # A label of the operator's.
      environment = "test";
    });
  # The labels are all that the alert has: an organization or the name of an
  # alert rule among them fails the test.
  firing = labels: summary: {
    exp_labels = identity // labels;
    exp_annotations.summary = summary "Grafana ${unit} on ${(identity // labels).machine}";
  };

  queriesFailing = let
    queries = labels: sample "grafana_plugin_request_total" ({exported_endpoint = "queryData";} // labels);
    # Unavailable from the start until 30m, when the queries end too.
    failing = labels: status: [
      (queries (labels // status "error" // {status_source = "downstream";}) "0+2x30 60x40")
      (queries (labels // status "ok") "0+8x30 240x40")
      # Cancelled queries do not hide failures.
      (queries (labels // status "cancelled") "0+1000x70")
    ];
    plain = status: {inherit status;};
    prometheus = {plugin_id = "prometheus";};
    operator = {machine = "m2";} // relabelled prometheus;
    fires = labels: firing labels (server: "20% of the queries of ${server} to data sources of type prometheus fail. A data source may be unreachable, or refuse the queries.");
  in
    scenario {
      alert = "IdrGrafanaDatasourceQueriesFailing";
      input =
        failing prometheus plain
        ++ failing operator (status: relabelled {inherit status;})
        ++ [
          # Failed health checks, cancelled queries, and successes where the
          # operator's label says otherwise.
          (queries {
            plugin_id = "loki";
            exported_endpoint = "checkHealth";
            status = "error";
          } "0+10x70")
          (queries {
            plugin_id = "loki";
            status = "cancelled";
          } "0+10x70")
          (queries {
            plugin_id = "loki";
            status = "error";
            exported_status = "ok";
          } "0+10x70")
          # Few queries, and a small share of failures.
          (queries {
            plugin_id = "tempo";
            status = "error";
          } "0+0.5x70")
          (queries {
            plugin_id = "alertmanager";
            status = "error";
          } "0+1x70")
          (queries {
            plugin_id = "alertmanager";
            status = "ok";
          } "0+30x70")
        ];
      at = {
        "15m" = [];
        "25m" = [(fires prometheus) (fires operator)];
        "45m" = [];
      };
    };

  # A status collides where the handler does.
  requests = series: labels: status_code:
    sample "grafana_http_request_duration_seconds_${series}" ({method = "GET";}
      // labels
      // (
        if labels ? exported_handler
        then relabelled {inherit status_code;}
        else {inherit status_code;}
      ));
  query = {handler = "/api/ds/query";};
  dashboard = {machine = "m2";} // relabelled {handler = "/api/dashboards/uid/:uid";};
  search = {handler = "/api/search/";};
  handlerOf = labels: labels.exported_handler or labels.handler;
  # Probes, scrapes and streams, also where the operator's label says otherwise.
  background =
    map (handler: {inherit handler;}) ["/api/health" "/healthz" "/metrics" "/api/live/ws"]
    ++ [(query // {exported_handler = "/api/health";})];

  dashboardsSlow = let
    # Requests within ten seconds, and all.
    durations = le: status: fast: all: labels: [
      (requests "bucket" (labels // {inherit le;}) status fast)
      (requests "count" labels status all)
    ];
    slow = le: durations le "200" "0+1x30 30x30" "0+4x30 120x30";
    others = [{handler = "/d/:uid/:slug";} dashboard];
    tags = {handler = "/api/dashboards/tags";};
  in
    scenario {
      alert = "IdrGrafanaDashboardsSlow";
      input =
        slow "10.0" query
        ++ [(requests "bucket" (query // {le = "25.0";}) "200" "0+4x30 120x30")]
        ++ lib.concatMap (slow "10") others
        ++ lib.concatMap (slow "10.0") (background ++ [search {handler = "/apis/*";}])
        # Few requests, requests of which 15% are slow, and slow failures
        # beside fast successes.
        ++ durations "10.0" "200" "0x60" "0+1x60" {handler = "/api/dashboards/home";}
        ++ durations "10.0" "200" "0+17x60" "0+20x60" {handler = "/d-solo/:uid/:slug";}
        ++ durations "10.0" "504" "0x60" "0+10x60" tags
        ++ durations "10.0" "200" "0+4x60" "0+4x60" tags;
      at = {
        "15m" = [];
        "25m" = map (labels: firing labels (server: "${server} takes more than 10 seconds for 75% of the successful requests to ${handlerOf labels}.")) ([query] ++ others);
        "50m" = [];
      };
    };

  requestsFailing = let
    count = requests "count";
    failing = labels: [
      (count labels "500" "0+1x30 30x30")
      (count labels "200" "0+9x60")
      # Client errors do not hide failures.
      (count labels "400" "0+1000x60")
    ];
    affected = [query search dashboard];
    folders = {handler = "/api/folders/";};
  in
    scenario {
      alert = "IdrGrafanaRequestsFailing";
      input =
        lib.concatMap failing affected
        ++ map (labels: count labels "503" "0+10x60") background
        ++ [
          # Client errors alone, also where the operator's label says otherwise.
          (count {handler = "/api/user/";} "400" "0+10x60")
          (sample "grafana_http_request_duration_seconds_count" {
            handler = "/api/user/";
            status_code = "500";
            exported_status_code = "400";
          } "0+10x60")
          # A few failures and a small share of failures.
          (count {handler = "/login";} "500" "0x5 4x54")
          (count folders "500" "0+1x60")
          (count folders "200" "0+30x60")
        ];
      at = {
        "15m" = [];
        "25m" = map (labels: firing labels (server: "${server} answers 10% of the requests to ${handlerOf labels} with a server error, not counting client errors.")) affected;
        "45m" = [];
      };
    };

  # Events of two organizations that go on for 40 minutes, a single one on m2,
  # one every 11 minutes on m3 and a restart of m4.
  keepsHappening = alert: metric: labels: summary:
    scenario {
      inherit alert;
      input =
        map (org: sample metric (labels // {inherit org;}) "0+1x40 40x40") ["1" "2"]
        ++ lib.mapAttrsToList (machine:
          sample metric (labels
            // {
              org = "1";
              inherit machine;
            })) {
          m2 = "0x5 1x75";
          m3 = "0x10 1x10 2x10 3x10 4x31";
          m4 = "7x20 0x60";
        };
      at = {
        "15m" = [];
        "35m" = [(firing {} summary) (firing {machine = "m3";} summary)];
        "75m" = [];
      };
    };
in {
  _class = "service";
  config.idr.telemetry.alerts.idr-grafana.tests = [
    queriesFailing
    dashboardsSlow
    requestsFailing
    (keepsHappening "IdrGrafanaRuleEvaluationsFailing" "grafana_alerting_rule_evaluation_failures_total" {} (server: "${server} keeps failing to evaluate the alert rules that it manages. Their alerts may not fire."))
    (keepsHappening "IdrGrafanaRuleEvaluationsMissed" "grafana_alerting_schedule_rule_evaluations_missed_total" {name = "NodeLoad";} (server: "${server} keeps skipping scheduled evaluations of the alert rules that it manages. Rules may take longer than their interval, or Grafana may be overloaded."))
  ];
}
