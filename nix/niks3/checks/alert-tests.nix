# Tests of the alerts of a niks3 server, as a module of its service. promtool
# runs them while a machine with a collector is built.
{
  config,
  lib,
  ...
}: let
  inherit (config.idr) mesh telemetry;
  unit = config.systemd.unitName;
  # With the labels that the module itself gives its metrics.
  own =
    telemetry.labels
    // {
      source = unit;
      endpoint = "niks3";
      machine = "m1";
    };
  server = labels: "niks3 ${unit} on ${labels.machine or "m1"}";
  sample = metric: labels: values: {inherit metric labels values;};
  firing = labels: summary: {
    exp_labels = own // labels;
    exp_annotations = {inherit summary;};
  };

  # `at` has the alerts that fire at each time. The same series from
  # `elsewhere` must add none.
  scenario = {
    alert,
    input,
    at,
    interval ? "1m",
    elsewhere ? [
      (labels: labels // {source = "other";})
      (labels:
        labels
        // {
          endpoint = "other";
          machine = "${labels.machine}-other";
        })
    ],
  }: {
    inherit interval;
    input_series = lib.concatMap (place:
      map ({
        metric,
        labels,
        values,
      }: {
        series = "${metric}{${lib.concatStringsSep ", " (lib.mapAttrsToList (name: value: "${name}=${builtins.toJSON value}") (place (own // labels)))}}";
        inherit values;
      })
      input) ([lib.id] ++ elsewhere);
    alert_rule_test =
      lib.mapAttrsToList (eval_time: exp_alerts: {
        inherit eval_time exp_alerts;
        alertname = alert;
      })
      at;
  };

  # Beside labels of the operator's with the names of the server's.
  relabelled = route: {
    machine = "m2";
    route = "ops";
    exported_route = route;
  };

  requestsFailing = let
    requests = labels: status: sample "niks3_http_requests_total" (labels // {inherit status;});
    relabelledRequests = status:
      sample "niks3_http_requests_total" (relabelled "POST /api/pushes"
        // {
          status = "ops";
          exported_status = status;
        });
    failures = "0+1x30 30x30";
    successes = "0+9x60";
    push = {route = "POST /api/pushes";};
    proxy = {route = "/{path...}";};
    fires = labels: route: firingRoute labels "${server labels} answers 10% of the requests to ${route} with a server error or 429 for S3 throttling, not counting other client errors.";
  in
    scenario {
      alert = "IdrNiks3RequestsFailing";
      input = [
        (requests push "500" failures)
        (requests push "201" successes)
        (relabelledRequests "500" failures)
        (relabelledRequests "201" successes)
        # Throttling by S3, which lookups of missing paths do not hide. The
        # share would be 11.11% if the total lacked the 429s.
        (requests proxy "429" failures)
        (requests proxy "200" successes)
        (requests proxy "404" "0+1000x60")
        # Probes, a few failures and a small share of failures.
        (requests {route = "GET /readyz";} "503" "0+10x60")
        (requests {route = "GET /api/pins";} "500" "0x5 4x54")
        (requests {route = "POST /api/objects/exists";} "500" "0+1x60")
        (requests {route = "POST /api/objects/exists";} "200" "0+30x60")
        (requests {route = "GET /api/closures/{key}";} "404" "0+10x60")
      ];
      at = {
        "15m" = [];
        "25m" = [
          (fires push push.route)
          (fires proxy proxy.route)
          (fires (relabelled push.route) push.route)
        ];
        "45m" = [];
      };
    };

  # The HTTP alerts add up the other labels.
  firingRoute = labels: summary: {
    exp_labels =
      {
        source = unit;
        machine = "m1";
      }
      // labels;
    exp_annotations = {inherit summary;};
  };

  requestsSlow = let
    # Requests within five seconds, and all.
    requests = labels: le: fast: all: [
      (sample "niks3_http_request_duration_seconds_bucket" (labels // {inherit le;}) fast)
      (sample "niks3_http_request_duration_seconds_count" labels all)
    ];
    slow = labels: le: requests labels le "0+1x30 30x30" "0+2x30 60x30";
    route = "POST /api/closures/exists";
    fires = labels: firingRoute labels "${server labels} takes more than 5 seconds for a tenth of the requests to ${route}.";
  in
    scenario {
      alert = "IdrNiks3RequestsSlow";
      input =
        slow {inherit route;} "5.0"
        ++ slow (relabelled route) "5"
        # The farm's stream, commits, downloads and probes.
        ++ lib.concatMap (route: slow {inherit route;} "5.0") [
          "POST /api/farm/lead"
          "POST /api/pushes/{id}/complete"
          "/{path...}"
          "GET /readyz"
        ]
        # Few requests, and fast ones.
        ++ requests {route = "GET /api/pins";} "5.0" "0x60" "0+1x60"
        ++ requests {route = "POST /api/pushes/{id}/sign";} "5.0" "0+2x60" "0+2x60";
      at = {
        "20m" = [];
        "30m" = [(fires {inherit route;}) (fires (relabelled route))];
        "50m" = [];
      };
    };

  poolExhausted = scenario {
    alert = "IdrNiks3DatabasePoolExhausted";
    input = [
      (sample "niks3_db_connections_in_use" {} "0 10x14 5x10")
      (sample "niks3_db_connections_max" {} "0 10x25")
      # Before its first refresh.
      (sample "niks3_db_connections_in_use" {machine = "m2";} "0x26")
      (sample "niks3_db_connections_max" {machine = "m2";} "0x26")
    ];
    at = {
      "10m" = [];
      "12m" = [(firing {} "${server {}} has used every connection of its database pool for 10 minutes. Requests wait for a free one.")];
      "17m" = [];
    };
  };

  commitsSlow = let
    commits = labels: sum: count: [
      (sample "niks3_commit_duration_seconds_sum" labels sum)
      (sample "niks3_commit_duration_seconds_count" labels count)
    ];
  in
    scenario {
      alert = "IdrNiks3CommitsSlow";
      input =
        commits {} "0+45x20 900x40" "0+1x20 20x40"
        # Two slow commits, and many fast ones.
        ++ commits {machine = "m2";} "0 100 200x58" "0 1 2x58"
        ++ commits {machine = "m3";} "0+10x60" "0+1x60";
      at = {
        "10m" = [];
        "15m" = [(firing {} "${server {}} takes 45s on average to commit a push. Clients give up after one minute.")];
        "58m" = [];
      };
    };

  collectionFailed = let
    up = sample "up";
    failed = labels: sample "niks3_gc_runs_total" ({result = "failed";} // labels);
    operator = {
      machine = "m2";
      result = "ops";
    };
    fires = labels: firing ({result = "failed";} // labels) "Garbage collection of ${server labels} failed in the last hour.";
    twice = [(fires {}) (fires (operator // {exported_result = "failed";}))];
  in
    scenario {
      alert = "IdrNiks3GarbageCollectionFailed";
      input = [
        # A first failure at 20m and a second at 120m.
        (up {} "1x200")
        (failed {} "_x20 1x99 2x80")
        (up operator "1x200")
        (failed (operator // {exported_result = "failed";}) "_x20 1x99 2x80")
        # Failures from before monitoring began, and failed scrapes.
        (up {machine = "m3";} "1x29 0x1 1x168")
        (failed {machine = "m3";} "3x29 stale _x1 3x168")
        # A restart at 25m and another failure at 35m, which brings the
        # counter to its earlier value.
        (up {machine = "m4";} "1x24 0 1x174")
        (failed {machine = "m4";} "1x24 stale _x9 1x165")
        # Successful runs.
        (up {machine = "m5";} "1x200")
        (failed {
          machine = "m5";
          result = "succeeded";
        } "_x20 1+1x180")
      ];
      at = {
        "19m" = [];
        "25m" = twice;
        "60m" = twice ++ [(fires {machine = "m4";})];
        "100m" = [];
        "125m" = twice;
        "185m" = [];
      };
    };

  collectionSlow = let
    run = labels: seconds: [
      (sample "niks3_gc_duration_seconds_sum" labels "0x10 ${seconds}x80")
      (sample "niks3_gc_duration_seconds_count" labels "0x10 1x80")
    ];
  in
    scenario {
      alert = "IdrNiks3GarbageCollectionSlow";
      # The half second keeps rounding from showing 2h 59m 59s.
      input = run {} "10800.5" ++ run {machine = "m2";} "3600";
      at = {
        "5m" = [];
        "15m" = [(firing {} "Garbage collection of ${server {}} took 3h 0m 0s.")];
        "80m" = [];
      };
    };

  uploadsSkipped = scenario {
    alert = "IdrNiks3UploadsSkipped";
    input = [(sample "niks3_upload_skipped_paths_total" {} "0x5 2x80")];
    at = {
      "4m" = [];
      "10m" = [(firing {severity = "info";} "Clients of ${server {}} skipped store paths above its size limit in the last hour.")];
      "80m" = [];
    };
  };

  # The alerts of a cache, which replicas of any source name share on the mesh.
  group = lib.optionalString mesh.enable "-${mesh.id}";
  standby = {
    source = "${unit}-standby";
    machine = "m2";
  };
  cacheScenario = settings:
    scenario ({
        interval = "5m";
        elsewhere = [
          (labels:
            labels
            // (
              if mesh.enable
              then {idr_niks3_cache = "other";}
              else {source = "other";}
            ))
        ];
      }
      // settings);
  firingCache = labels: summary: {
    exp_labels =
      if mesh.enable
      then {idr_niks3_cache = mesh.id;}
      else
        {
          source = unit;
          machine = "m1";
        }
        // labels;
    exp_annotations.summary = "${
      if mesh.enable
      then "The niks3 cache ${unit} with mesh ID ${mesh.id}"
      else server labels
    } ${summary}";
  };

  uploadsStuck = let
    # A lone burst at 3h, and growth by 12 an hour from 7h to 11h and from 14h.
    pending = labels: sample "niks3_pending_closures" labels "5x35 25x47 25+1x48 73x35 73+1x60";
    commits = sample "niks3_commit_duration_seconds_count";
  in
    cacheScenario {
      alert = "IdrNiks3UploadsStuck";
      # Uploads are committed from 14h, on the mesh by another replica than
      # the first.
      input =
        [
          (pending {})
          (commits {endpoint = "other";} "0+1x229")
        ]
        ++ (
          if mesh.enable
          then [
            (pending standby)
            (commits {} "3x229")
            (commits standby "0x167 1+1x61")
          ]
          else [(commits {} "3x167 4+1x61")]
        );
      at = {
        # The burst is still within three hours, but no longer within one.
        "5h30m" = [];
        "9h30m" = [];
        "10h30m" = [(firingCache {} "has 12 more pending uploads than an hour ago and commits none. Their number has kept growing for at least two hours.")];
        "12h" = [];
        "18h" = [];
      };
    };

  collectionOverdue = let
    lastRun = sample "niks3_gc_last_run_timestamp_seconds";
    overdue = labels: firingCache labels "is overdue for its daily garbage collection. No run has succeeded for at least 36 hours.";
    fresh = {machine = "m3";};
    neverRan = lib.optional (!mesh.enable) (overdue fresh);
  in
    cacheScenario {
      alert = "IdrNiks3GarbageCollectionOverdue";
      input =
        [
          # Runs at 1h and 37h30m, with a restart at 2h.
          (lastRun (lib.optionalAttrs mesh.enable standby) "0x11 3600x11 0x425 135000x10")
          (lastRun {endpoint = "other";} "0+300x460")
        ]
        ++ (
          if mesh.enable
          # A replica that never collects, and leaves at 20h.
          then [(lastRun {} "0x239 stale")]
          else [
            (lastRun fresh "0x460")
            # Collects on another calendar.
            (lastRun {
              machine = "m4";
              idr_niks3_gc = "";
            } "0x460")
          ]
        );
      at = {
        "35h50m" = [];
        "36h30m" = neverRan;
        "37h10m" = [(overdue {})] ++ neverRan;
        "37h30m" = neverRan;
        "38h" = neverRan;
      };
    };
in {
  _class = "service";
  config.idr.telemetry.alerts = {
    idr-niks3.tests =
      [requestsFailing requestsSlow poolExhausted commitsSlow collectionFailed collectionSlow]
      ++ lib.optional telemetry.alerts.idr-niks3.rules.IdrNiks3UploadsSkipped.enable uploadsSkipped;
    "idr-niks3-uploads${group}".tests = [uploadsStuck];
    "idr-niks3-gc${group}".tests = [collectionOverdue];
  };
}
