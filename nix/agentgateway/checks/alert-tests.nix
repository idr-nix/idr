# Tests of the alerts on agentgateway's traffic, as a module of its service.
# promtool runs them while a machine with a collector is built.
{
  config,
  lib,
  ...
}: let
  promql = import ../../telemetry/checks/promql.nix {inherit lib;};
  inherit (import ../../telemetry/promql.nix {inherit lib;}) value;
  inherit (promql) sample relabelled;
  unit = config.systemd.unitName;
  scenario = promql.scenario {
    source = unit;
    endpoint = "agentgateway";
    # A label of the operator's, which the alerts do not have.
    environment = "test";
  };
  # `labels` has the alert's own dimensions, whose names are `names`. `measured`
  # has the text of each placeholder for the alert's value.
  fires = alert: names: measured: machine: labels: let
    expansions =
      {
        "{{ $labels.machine }}" = machine;
        "{{ $labels.source }}" = unit;
      }
      // lib.listToAttrs (map (name: lib.nameValuePair (value name) (labels."exported_${name}" or labels.${name})) names)
      // measured;
  in {
    exp_labels =
      {
        source = unit;
        inherit machine;
      }
      // labels;
    exp_annotations =
      lib.mapAttrs (_: lib.replaceStrings (lib.attrNames expansions) (lib.attrValues expansions))
      config.idr.telemetry.alerts.idr-agentgateway-traffic.rules.${alert}.annotations;
  };
  exported = lib.mapAttrs' (name: lib.nameValuePair "exported_${name}");

  # Counts every minute from 11m until 40m, so that the fifth minute's count is
  # complete at 15m.
  climb = perMinute: "${toString perMinute}+${toString perMinute}x29 ${toString (30 * perMinute)}x30";
  steady = perMinute: "0x10 ${climb perMinute}";
  restarted = before: perMinute: "${toString before}x10 ${climb perMinute}";
  # The first event creates the series, which increase() does not count.
  created = "_x10 1 2+1x29 31x30";
  # Four in ten minutes.
  few = "0+0.4x70";
  burst = count: "0x10 ${toString count}x60";
  whileSteady = firing: {
    # The burst is still in the range.
    "19m" = [];
    "29m" = [];
    "30m" = firing;
    "40m" = firing;
    "50m" = [];
  };

  api = {
    route = "default/api";
    backend = "api";
  };
  otherRoute = api // {route = "default/other";};
  otherBackend = api // {backend = "other";};
  success = {
    status = "200";
    reason = "Upstream";
  };
  request = machine: labels:
    sample "agentgateway_requests_total" ({
        inherit machine;
        protocol = "http";
        method = "GET";
        bind = "bind/80";
        gateway = "default/default";
        listener = "llm";
        route_rule = "unknown";
      }
      // labels);

  # `counted` has two kinds of responses that count together, and `ignored`
  # those that count only as requests.
  responses = {
    alert,
    counted,
    ignored,
  }: let
    first = lib.head counted;
    firing = machine:
      fires alert ["route" "backend"] {
        "{{ $value | humanizePercentage }}" =
          # One in 19 requests.
          if lib.elem machine ["mixed" "relabelled"]
          then "5.263%"
          else "100%";
      }
      machine;
  in
    scenario {
      inherit alert;
      input =
        [
          # Successes of another route, or of another backend of the same route,
          # do not hide the responses.
          (request "only" (api // first) (steady 1))
          (request "only" (otherRoute // success) (steady 1000))
          (request "only" (otherBackend // success) (steady 1000))
          (request "created" (api // first) created)
          (request "restarted" (api // first) (restarted 100 1))
          # Over 5%, and under.
          (request "mixed" (api // first) (steady 1))
          (request "mixed" (api // success) (steady 18))
          (request "tolerated" (api // first) (steady 1))
          (request "tolerated" (api // success) (steady 20))
          # What does not count is a request nevertheless.
          (request "diluted" (api // first) (steady 1))
          (request "diluted" (api // lib.head ignored) (steady 20))
          (request "relabelled" (relabelled (api // first)) (steady 1))
          (request "relabelled" (relabelled (api // success)) (steady 18))
          # The operator has a label of only one of the names.
          (request "reason" (api // {inherit (first) status;} // relabelled {inherit (first) reason;}) (steady 1))
          # The operator's labels say otherwise.
          (request "disguised" (api // lib.head ignored // exported first) (steady 1))
          # Enough only if the routes or the backends counted together.
          (request "few" (api // first) few)
          (request "few" (otherRoute // first) few)
          (request "few" (otherBackend // first) few)
          (request "relabelled-few" (relabelled (api // first)) few)
          (request "relabelled-few" (relabelled (otherRoute // first)) few)
          (request "relabelled-few" (relabelled (otherBackend // first)) few)
          (request "burst" (api // first) (burst 20))
        ]
        # Enough at 15m only together.
        ++ map (kind: request "split" (api // kind) (steady 0.5)) counted
        ++ lib.concatMap (kind: [
          (request "ignored" (api // kind) (steady 10))
          (request "overruled" (api // first // exported kind) (steady 10))
        ])
        ignored;
      at =
        whileSteady
        (map (machine: firing machine api) ["only" "created" "restarted" "mixed" "reason" "disguised" "split"]
          ++ [(firing "relabelled" (relabelled api))]);
    };

  failing = responses {
    alert = "IdrAgentgatewayRequestsFailing";
    counted = [
      {
        status = "503";
        reason = "UpstreamFailure";
      }
      {
        status = "502";
        reason = "Upstream";
      }
    ];
    ignored = [
      {
        status = "503";
        reason = "DirectResponse";
      }
      {
        status = "503";
        reason = "Overload";
      }
      {
        status = "429";
        reason = "Upstream";
      }
      {
        status = "429";
        reason = "RateLimit";
      }
    ];
  };

  throttled = responses {
    alert = "IdrAgentgatewayUpstreamThrottled";
    counted =
      map (method: {
        status = "429";
        reason = "Upstream";
        inherit method;
      })
      ["GET" "POST"];
    ignored = [
      {
        status = "429";
        reason = "RateLimit";
      }
      {
        status = "429";
        reason = "DirectResponse";
      }
      {
        status = "502";
        reason = "Upstream";
      }
    ];
  };

  shed = {
    alert,
    metric,
    unrelated,
  }: let
    http = {bind = "bind/80";};
    https = {bind = "bind/443";};
    count = name: machine: labels: sample name ({inherit machine;} // labels);
    rejected = count metric;
    firing = fires alert ["bind"] {};
  in
    scenario {
      inherit alert;
      input = [
        (rejected "shedding" http (steady 1))
        (rejected "shedding" https "0x70")
        (rejected "created" http created)
        (rejected "restarted" http (restarted 100 1))
        (rejected "relabelled" (relabelled http) (steady 1))
        # Enough only if the binds counted together.
        (rejected "few" http few)
        (rejected "few" https few)
        (rejected "relabelled-few" (relabelled http) few)
        (rejected "relabelled-few" (relabelled https) few)
        (rejected "burst" http (burst 20))
        (count unrelated "unrelated" http (steady 10))
      ];
      at =
        whileSteady
        (map (machine: firing machine http) ["shedding" "created" "restarted"]
          ++ [(firing "relabelled" (relabelled http))]);
    };
  requestsShed = "agentgateway_requests_shed_total";
  connectionsShed = "agentgateway_downstream_connections_shed_total";

  slow = let
    alert = "IdrAgentgatewayFirstTokenSlow";
    large = {gen_ai_request_model = "large";};
    small = {gen_ai_request_model = "small";};
    firstToken = part: machine: labels:
      sample "agentgateway_gen_ai_server_time_to_first_token_${part}" ({
          inherit machine;
          gen_ai_response_model = "first";
          gen_ai_system = "openai";
          route = "default/api";
        }
        // labels);
    observed = machine: labels: count: seconds: [
      (firstToken "count" machine labels count)
      (firstToken "sum" machine labels seconds)
    ];
    second = {gen_ai_response_model = "second";};
    firing = fires alert ["gen_ai_request_model"] {"{{ $value | humanizeDuration }}" = "31s";};
  in
    scenario {
      inherit alert;
      input = lib.concatLists [
        # Another model's fast answers do not hide the slow ones. The twentieth
        # observation is at 15m.
        (observed "slow" large (steady 4) (steady 124))
        (observed "slow" small (steady 1000) (steady 1000))
        (observed "restarted" large (restarted 100 4) (restarted 9000 124))
        (observed "relabelled" (relabelled large) (steady 4) (steady 124))
        # Enough at 15m only together.
        (observed "split" large (steady 2) (steady 62))
        (observed "split" (large // second) (steady 2) (steady 62))
        # Averages of 29 seconds, in one series and over two.
        (observed "tolerated" large (steady 4) (steady 116))
        (observed "averaged" large (steady 2) (steady 106))
        (observed "averaged" (large // second) (steady 2) (steady 10))
        # 19 in ten minutes, and enough only if the models counted together.
        (observed "few" large "0+1.9x70" "0+190x70")
        (observed "few" small "0+1.9x70" "0+190x70")
        (observed "relabelled-few" (relabelled large) "0+1.9x70" "0+190x70")
        (observed "relabelled-few" (relabelled small) "0+1.9x70" "0+190x70")
        (observed "burst" large (burst 20) (burst 2000))
        (observed "idle" large "0x70" "0x70")
        # Requests to a provider that reports no token times.
        [(request "unmeasured" (api // success) (steady 100))]
      ];
      at =
        whileSteady
        (map (machine: firing machine large) ["slow" "restarted" "split"]
          ++ [(firing "relabelled" (relabelled large))]);
    };
in {
  _class = "service";
  config.idr.telemetry.alerts.idr-agentgateway-traffic.tests = [
    failing
    throttled
    (shed {
      alert = "IdrAgentgatewayRequestsShed";
      metric = requestsShed;
      unrelated = connectionsShed;
    })
    (shed {
      alert = "IdrAgentgatewayConnectionsShed";
      metric = connectionsShed;
      unrelated = requestsShed;
    })
    slow
  ];
}
