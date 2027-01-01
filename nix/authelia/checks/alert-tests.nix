# Tests of the alerts on Authelia's own metrics, as a module of its service.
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
      endpoint = "authelia";
      # A label of the operator's, which the alerts do not have.
      environment = "test";
    });
  firing = labels: summary: {
    exp_labels = identity // labels;
    exp_annotations.summary = summary "Authelia ${unit} on ${(identity // labels).machine}";
  };

  # What an alert tells apart.
  instance = name: {machine = name;};
  endpoint = name: {exported_endpoint = name;};
  oidc = name: "the OpenID Connect endpoint ${name}";

  failing = {
    alert,
    metric,
    by,
    # Codes that each raise the alert, and codes that count as neither failure
    # nor success.
    failures ? ["500"],
    ignored ? ["400" "401" "403" "407"],
    summary,
  }: let
    responses = name: code: sample metric (by name // code);
    plain = code: {inherit code;};
    # Failures until 30m, which ignored responses do not hide.
    affected = name: failure: status:
      [
        (responses name (status failure) "0+1x30 30x30")
        (responses name (status "200") "0+9x60")
      ]
      ++ map (code: responses name (status code) "0+1000x60") ignored;
  in
    scenario {
      inherit alert;
      input =
        lib.concatMap (failure:
          affected "plain-${failure}" failure plain
          ++ affected "relabelled-${failure}" failure (code: relabelled {inherit code;}))
        failures
        # Ignored responses alone, also where the operator's label says otherwise.
        ++ map (code: responses "denied" (plain code) "0+10x60") ignored
        ++ [
          (responses "denied" {
            code = "500";
            exported_code = "403";
          } "0+10x60")
          # Only failures, but four in ten minutes.
          (responses "quiet" (plain "500") "0+0.4x60")
          # Failures of 4%, with redirects among the successes.
          (responses "healthy" (plain "500") "0+1x60")
          (responses "healthy" (plain "200") "0+12x60")
          (responses "healthy" (plain "302") "0+12x60")
        ];
      at = {
        "15m" = [];
        "25m" =
          map (name: firing (by name) (summary name))
          (lib.concatMap (failure: ["plain-${failure}" "relabelled-${failure}"]) failures);
        "45m" = [];
      };
    };

  slow = {
    alert,
    metric,
    by,
    label,
    # Values of the label that mean success, and one that does not.
    successes,
    failure,
    summary,
  }: let
    # Requests within five seconds, and all.
    durations = name: le: status: fast: all: [
      (sample "${metric}_bucket" (by name // status // {inherit le;}) fast)
      (sample "${metric}_count" (by name // status) all)
    ];
    succeeded = {${label} = lib.head successes;};
    # Slow until 30m, and fast from then on.
    affected = name: le: status:
      durations name le status "0+1x30 30+4x30" "0+4x60"
      ++ [(sample "${metric}_bucket" (by name // status // {le = "10.0";}) "0+4x60")];
  in
    scenario {
      inherit alert;
      input =
        affected "plain" "5" succeeded
        ++ affected "relabelled" "5.0" (relabelled {${label} = lib.last successes;})
        # Few successes, successes of which 15% are slow, and slow failures
        # beside fast successes.
        ++ durations "quiet" "5.0" succeeded "0x60" "0+0.5x60"
        ++ durations "healthy" "5.0" succeeded "0+17x60" "0+20x60"
        ++ durations "failing" "5.0" {${label} = failure;} "0x60" "0+10x60"
        ++ durations "failing" "5.0" succeeded "0+4x60" "0+4x60";
      at = {
        "15m" = [];
        "25m" = map (name: firing (by name) (summary name)) ["plain" "relabelled"];
        "50m" = [];
      };
    };
in {
  _class = "service";
  config.idr.telemetry.alerts.idr-authelia.tests = [
    (failing {
      alert = "IdrAutheliaRequestsFailing";
      metric = "authelia_request_duration_count";
      by = instance;
      summary = _: portal: "${portal} answers 10% of its HTTP requests with a server error, not counting client errors. Users may be unable to sign in.";
    })
    (failing {
      alert = "IdrAutheliaAuthorizationFailing";
      metric = "authelia_authz";
      by = instance;
      failures = ["400" "500"];
      ignored = ["401" "403" "407"];
      summary = _: portal: "${portal} answers 10% of the authorization requests from proxies with HTTP 400 or 5xx, not counting other client errors. The applications behind them may be unreachable. Check the scheme and host that the proxies forward, and Authelia's cookie domains.";
    })
    (failing {
      alert = "IdrAutheliaOidcFailing";
      metric = "authelia_request_duration_openid_connect_count";
      by = endpoint;
      summary = name: portal: "${portal} answers 10% of the requests to ${oidc name} with a server error, not counting client errors. Sign-in to its client applications may fail.";
    })
    (slow {
      alert = "IdrAutheliaAuthenticationSlow";
      metric = "authelia_authn_duration";
      by = instance;
      label = "success";
      successes = ["true"];
      failure = "false";
      summary = _: portal: "${portal} takes more than 5 seconds for 75% of the successful authentications. The user directory, the database or password hashing may be slow.";
    })
    (slow {
      alert = "IdrAutheliaOidcSlow";
      metric = "authelia_request_duration_openid_connect";
      by = endpoint;
      label = "code";
      successes = ["200" "303"];
      failure = "400";
      summary = name: portal: "${portal} takes more than 5 seconds for 75% of the successful requests to ${oidc name}. Sign-in to its client applications is slow.";
    })
  ];
}
