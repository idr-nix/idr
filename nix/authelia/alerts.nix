# The default alerts on Authelia's own metrics.
{unit}: {
  config,
  lib,
  ...
}: let
  inherit (import ../telemetry/promql.nix {inherit lib;}) either;
  inherit (config.idr) telemetry;
  own = ''source=${builtins.toJSON unit},endpoint="authelia"'';
  portal = "Authelia {{ $labels.source }} on {{ $labels.machine }}";
  percentage = "{{ $value | humanizePercentage }}";
  defaults = lib.mapAttrsRecursive (_: lib.mkDefault);
  byInstance = "sum by (machine, source)";
  # The collector's own endpoint label displaces Authelia's.
  byEndpoint = "sum by (machine, source, exported_endpoint)";
  oidcEndpoint = "the OpenID Connect endpoint {{ $labels.exported_endpoint }}";

  increase = {
    by,
    metric,
    label,
    values,
    range,
    matchers ? "",
  }: "${by} (${either label (name: ''${name}=~"${values}"'') (selected: "increase(authelia_${metric}{${own},${selected}${matchers}}[${range}])")})";

  # Client errors count as neither, so that they do not hide failures, unless
  # `failures` has their code.
  failing = failures: by: metric: let
    count = values:
      increase {
        inherit by metric values;
        label = "code";
        range = "10m";
      };
    failed = count failures;
  in {
    expr = ''
      ${failed} / ${count "[123]..|${failures}"} > 0.05
      and ${failed} >= 5
    '';
    for = "15m";
  };

  # Of the successes, which `values` of `label` select.
  slow = by: metric: label: values: let
    succeeded = series: matchers:
      increase {
        inherit by label values matchers;
        metric = "${metric}_${series}";
        range = "15m";
      };
    # Prometheus 3 stores Authelia's le="5" as "5.0".
    fast = succeeded "bucket" '',le=~"5([.]0)?"'';
    all = succeeded "count" "";
  in {
    expr = ''
      1 - ${fast} / ${all} > 0.2
      and ${all} >= 10
    '';
    for = "15m";
  };
in {
  _class = "service";
  # A ruler takes a group of one name only if every machine with the source
  # declares it alike, so the rules depend on no setting. Only scraped metrics
  # have the declaration's name as their endpoint.
  config.idr.telemetry.alerts = lib.mkIf (telemetry.collecting && (telemetry.metrics.authelia.tcp or null) != null) {
    idr-authelia.rules = defaults {
      IdrAutheliaRequestsFailing =
        failing "5.." byInstance "request_duration_count"
        // {
          annotations.summary = "${portal} answers ${percentage} of its HTTP requests with a server error, not counting client errors. Users may be unable to sign in.";
        };
      # Authelia's ext-authz endpoint answers 400 for an insecure scheme or a host
      # outside the configured cookie domains.
      IdrAutheliaAuthorizationFailing =
        failing "400|5.." byInstance "authz"
        // {
          annotations.summary = "${portal} answers ${percentage} of the authorization requests from proxies with HTTP 400 or 5xx, not counting other client errors. The applications behind them may be unreachable. Check the scheme and host that the proxies forward, and Authelia's cookie domains.";
        };
      IdrAutheliaOidcFailing =
        failing "5.." byEndpoint "request_duration_openid_connect_count"
        // {
          annotations.summary = "${portal} answers ${percentage} of the requests to ${oidcEndpoint} with a server error, not counting client errors. Sign-in to its client applications may fail.";
        };
      IdrAutheliaAuthenticationSlow =
        slow byInstance "authn_duration" "success" "true"
        // {
          annotations.summary = "${portal} takes more than 5 seconds for ${percentage} of the successful authentications. The user directory, the database or password hashing may be slow.";
        };
      IdrAutheliaOidcSlow =
        slow byEndpoint "request_duration_openid_connect" "code" "[23].."
        // {
          annotations.summary = "${portal} takes more than 5 seconds for ${percentage} of the successful requests to ${oidcEndpoint}. Sign-in to its client applications is slow.";
        };
    };
  };
}
