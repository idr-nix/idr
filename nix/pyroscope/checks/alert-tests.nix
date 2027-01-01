# Tests of Pyroscope's alerts on itself, as a module of the service of a
# replica, which has every group. promtool runs them while a machine with a
# collector is built.
{
  config,
  lib,
  ...
}: let
  promql = import ../../telemetry/checks/promql.nix {inherit lib;};
  inherit (promql) sample relabelled;
  scenario = promql.scenario own;
  unit = config.systemd.unitName;
  cluster = config.idr.telemetry.labels.idr_pyroscope_cluster;
  identity = {
    source = unit;
    machine = "m1";
  };
  own =
    identity
    // {
      endpoint = "pyroscope";
      idr_pyroscope_cluster = cluster;
      # A label of the operator's.
      environment = "test";
    };
  # The labels are all that the alert has: a tenant or a label of the
  # operator's among them fails the test.
  firing = labels: summary: {
    exp_labels = identity // labels;
    exp_annotations.summary = summary "Pyroscope ${unit} on ${(identity // labels).machine}";
  };

  profilesRejected = let
    discarded = sample "pyroscope_discarded_samples_total";
    limited = {reason = "rate_limited";};
    operator = {machine = "m2";} // relabelled limited;
    fires = labels: firing labels (server: "${server} rejected 30 profiles in 10 minutes (rate_limited).");
  in
    scenario {
      alert = "IdrPyroscopeProfilesRejected";
      input =
        # Enough only together.
        map (tenant: discarded (limited // {inherit tenant;}) "0+1.5x30 45x30") ["a" "b"]
        ++ [
          (discarded operator "0+3x30 90x30")
          # A burst, and a few profiles all the time.
          (discarded {reason = "invalid_labels";} "0x10 5000x50")
          (discarded {reason = "max_label_names_per_series";} "0+1x60")
        ]
        # Dropped on purpose.
        ++ lib.concatMap (reason: [
          (discarded {inherit reason;} "0+100x60")
          (discarded ({machine = "m2";} // relabelled {inherit reason;}) "0+100x60")
        ]) ["dropped_by_sampling_rules" "dropped_by_relabel_rules"];
      at = {
        "15m" = [];
        "28m" = [(fires limited) (fires operator)];
        "50m" = [];
      };
    };

  # Failures that go on for 40 minutes, and a single one.
  continuing = "0+1x40 40x40";
  once = "0x5 1x75";
  whileContinuing = alerts: {
    "15m" = [];
    "30m" = alerts;
    "75m" = [];
  };

  pushesRejected = let
    rejected = sample "pyroscope_distributor_rejected_requests_total";
    limit = {reason = "distributor_max_inflight_push_requests";};
    failing = [limit ({machine = "m2";} // relabelled limit)];
  in
    scenario {
      alert = "IdrPyroscopePushesRejected";
      input = map (labels: rejected labels continuing) failing ++ [(rejected (limit // {machine = "m3";}) once)];
      at = whileContinuing (map (labels: firing labels (server: "${server} keeps rejecting pushes, because it has reached a limit of the instance (${limit.reason}).")) failing);
    };

  segmentWritesFailing = let
    upload = sample "pyroscope_segment_writer_upload_duration_seconds_count";
    metadata = sample "pyroscope_segment_writer_store_metadata_duration_seconds_count";
    error = {status = "error";};
    success = {
      machine = "m5";
      status = "success";
    };
  in
    scenario {
      alert = "IdrPyroscopeSegmentWritesFailing";
      # Each kind of failure alone.
      input = [
        (upload error continuing)
        (metadata (error // {machine = "m2";}) continuing)
        (sample "pyroscope_segment_flush_service_head_errors" {machine = "m3";} continuing)
        (upload ({machine = "m4";} // relabelled error) continuing)
        (upload success continuing)
        (metadata success continuing)
        (upload (error // {machine = "m6";}) once)
      ];
      at = whileContinuing (map (machine: firing {inherit machine;} (server: "${server} keeps failing to write segments of new profiles to its storage or to record them in its metastore. Profiles can be lost or missing from queries.")) ["m1" "m2" "m3" "m4"]);
    };

  render = {route = "pyroscope_render";};
  # Below a path prefix.
  prefixed = {route = "profiles_querier_v1_querierservice_selectmergestacktraces";};
  queries = [render prefixed ({machine = "m2";} // relabelled render)];
  # Pushes, a probe and a request between Pyroscope's components.
  otherRoutes =
    map (route: {inherit route;}) ["push_v1_pusherservice_push" "ready" "/querier.v1.QuerierService/SelectMergeStacktraces"]
    ++ [(render // {exported_route = "ready";})];
  # A status collides where the route does.
  requests = series: labels: status_code:
    sample "pyroscope_request_duration_seconds_${series}" ({
        method = "GET";
        ws = "false";
      }
      // labels
      // (
        if labels ? exported_route
        then relabelled {inherit status_code;}
        else {inherit status_code;}
      ));
  routeOf = labels: labels.exported_route or labels.route;

  queriesFailing = let
    count = requests "count";
    failing = labels: [
      (count labels "500" "0+1x30 30x30")
      (count labels "200" "0+9x60")
      # Client errors do not hide failures.
      (count labels "400" "0+1000x60")
    ];
    labelValues = {route = "pyroscope_label_values";};
  in
    scenario {
      alert = "IdrPyroscopeQueriesFailing";
      input =
        lib.concatMap failing queries
        ++ map (labels: count labels "500" "0+10x60") otherRoutes
        ++ [
          # A few failures and a small share of failures.
          (count {route = "pyroscope_render_diff";} "500" "0x5 4x54")
          (count labelValues "500" "0+1x60")
          (count labelValues "200" "0+30x60")
        ];
      at = {
        "15m" = [];
        "25m" = map (labels: firing labels (server: "${server} answers 10% of the requests to ${routeOf labels} with a server error, not counting client errors.")) queries;
        "45m" = [];
      };
    };

  queriesSlow = let
    # Requests within ten seconds, and all.
    durations = le: status: fast: all: labels: [
      (requests "bucket" (labels // {inherit le;}) status fast)
      (requests "count" labels status all)
    ];
    slow = le: durations le "200" "0+1x30 30x30" "0+4x30 120x30";
    profileTypes = {route = "querier_v1_querierservice_profiletypes";};
  in
    scenario {
      alert = "IdrPyroscopeQueriesSlow";
      input =
        slow "10.0" render
        ++ [(requests "bucket" (render // {le = "25.0";}) "200" "0+4x30 120x30")]
        ++ lib.concatMap (slow "10") (lib.tail queries)
        ++ lib.concatMap (slow "10.0") otherRoutes
        # Few requests, requests of which 40% are slow, and slow failures
        # beside fast successes.
        ++ durations "10.0" "200" "0x60" "0+1x60" {route = "pyroscope_render_diff";}
        ++ durations "10.0" "200" "0+3x60" "0+5x60" {route = "pyroscope_label_values";}
        ++ durations "10.0" "504" "0x60" "0+10x60" profileTypes
        ++ durations "10.0" "200" "0+4x60" "0+4x60" profileTypes;
      at = {
        "15m" = [];
        "25m" = map (labels: firing labels (server: "${server} takes more than 10 seconds for 75% of the successful requests to ${routeOf labels}.")) queries;
        "50m" = [];
      };
    };

  raftState = sample "pyroscope_metastore_raft_state";
  leader = {state = "Leader";};
  # A replica under another service name.
  standby = {
    machine = "m2";
    source = "${unit}-standby";
  };
  leaderMissing = input: at:
    scenario {
      alert = "IdrPyroscopeLeaderMissing";
      inherit input;
      at = lib.mapAttrs (_: missing:
        lib.optional missing {
          exp_labels.idr_pyroscope_cluster = cluster;
          exp_annotations.summary = "No replica of the Pyroscope cluster with mesh ID ${cluster} has reported to be the metastore's Raft leader for 5 minutes. Without a leader, writes and queries fail. If they work, the leader's metrics do not arrive.";
        })
      at;
      # Another replica's leadership counts, so copies would hide the alert.
      elsewhere = [];
    };

  # m1 hands over to the standby, which steps down at 40m. Every replica
  # reports that it does not lead, until m1 leads again at 60m.
  leaderHandover = leaderMissing ([
      (raftState leader "1x20 0x38 1x20")
      (raftState (leader // standby) "0x22 1x16 0x40")
      (raftState (standby // {state = "Follower";}) "1x80")
    ]
    # Leaders of another cluster and of a single instance, another endpoint,
    # and a follower where the operator's label says otherwise.
    ++ map (labels: raftState (leader // {machine = "m3";} // labels) "1x80") [
      {idr_pyroscope_cluster = "other";}
      {idr_pyroscope_cluster = null;}
      {endpoint = "other";}
      {exported_state = "Follower";}
    ]) {
    "35m" = false;
    "43m" = false;
    "50m" = true;
    "65m" = false;
  };

  # The only leader's metrics end at 20m. Its last sample counts for two
  # minutes, not for Prometheus's usual five.
  leaderGone =
    leaderMissing [
      (raftState leader "1x20")
      (raftState (standby // relabelled leader) "_x40 1x20")
    ] {
      "25m" = false;
      "29m" = true;
      "45m" = false;
    };
in {
  _class = "service";
  config.idr.telemetry.alerts = {
    idr-pyroscope.tests = [
      profilesRejected
      pushesRejected
      segmentWritesFailing
      queriesFailing
      queriesSlow
    ];
    "idr-pyroscope-metastore-${cluster}".tests = [leaderHandover leaderGone];
  };
}
