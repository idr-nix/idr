# The default alerts on the traffic of agentgateway. A ruler takes a group of
# one name only if every machine with the source declares it alike, so the
# rules depend on no setting.
{
  lib,
  unit,
}: let
  inherit (import ../telemetry/promql.nix {inherit lib;}) either value;
  own = ''source=${builtins.toJSON unit},endpoint="agentgateway"'';
  gateway = "agentgateway {{ $labels.source }} on {{ $labels.machine }}";
  percentage = "{{ $value | humanizePercentage }}";

  increases = labels: selected: let
    by = ["machine" "source"] ++ lib.concatMap (label: [label "exported_${label}"]) labels;
  in "sum by (${lib.concatStringsSep ", " by}) (${selected})";
  increase = metric: matchers: "increase(agentgateway_${metric}{${own}${matchers}}[10m])";

  # All models share a route, and each has a backend of its own.
  perBackend = increases ["route" "backend"];
  backend = "backend ${value "backend"} on route ${value "route"}";
  requests = perBackend (increase "requests_total" "");
  # `reasons` is the operator and value that the reason has to match.
  share = statuses: reasons: let
    counted = perBackend (either "status" (label: ''${label}=~"${statuses}"'') (status:
      either "reason" (label: "${label}${reasons}") (reason:
        increase "requests_total" ",${status},${reason}")));
  in {
    expr = "(${counted} >= 5) / ${requests} > 0.05";
    for = "15m";
  };

  shed = metric: {
    expr = "${increases ["bind"] (increase metric "")} >= 5";
    for = "15m";
  };

  firstToken = series: increases ["gen_ai_request_model"] (increase "gen_ai_server_time_to_first_token_${series}" "");
in {
  IdrAgentgatewayRequestsFailing =
    # The configuration asks for a direct response, and an overload has its own
    # alerts.
    share "5.." ''!~"DirectResponse|Overload"''
    // {
      annotations.summary = "${gateway} answers ${percentage} of the requests to ${backend} with a server error. The upstream may be failing or unreachable.";
    };
  IdrAgentgatewayUpstreamThrottled =
    share "429" ''="Upstream"''
    // {
      annotations.summary = "The upstream of ${backend} of ${gateway} rejects ${percentage} of the requests with HTTP 429. Its rate limit or quota may be exhausted.";
    };
  IdrAgentgatewayRequestsShed =
    shed "requests_shed_total"
    // {
      annotations.summary = "${gateway} keeps rejecting requests on ${value "bind"}, because too many are in flight.";
    };
  IdrAgentgatewayConnectionsShed =
    shed "downstream_connections_shed_total"
    // {
      annotations.summary = "${gateway} keeps dropping new connections on ${value "bind"}, because it is at its connection limit.";
    };
  # Not the whole request, as a client can keep a stream open for long.
  IdrAgentgatewayFirstTokenSlow = {
    expr = "${firstToken "sum"} / (${firstToken "count"} >= 20) > 30";
    for = "15m";
    annotations.summary = "${gateway} waits {{ $value | humanizeDuration }} on average for the first token of model ${value "gen_ai_request_model"}.";
  };
}
