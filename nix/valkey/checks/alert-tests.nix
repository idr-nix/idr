# Tests of the alerts on Valkey's persistence, replication and capacity, as a
# module of its service. promtool runs them while a machine with a collector is
# built.
{
  config,
  lib,
  ...
}: let
  promql = import ../../telemetry/checks/promql.nix {inherit lib;};
  inherit (promql) relabelled;
  unit = config.systemd.unitName;
  scenario = promql.scenario {
    source = unit;
    endpoint = "valkey";
    # A label of the operator's, which the alerts do not have.
    environment = "test";
  };
  sample = metric: machine: labels: promql.sample "redis_${metric}" ({inherit machine;} // labels);
  fires = alert:
    map (machine: {
      exp_labels = {
        source = unit;
        inherit machine;
      };
      exp_annotations = lib.mapAttrs (_: lib.replaceStrings ["{{ $labels.source }}" "{{ $labels.machine }}"] [unit machine]) config.idr.telemetry.alerts.idr-valkey-operations.rules.${alert}.annotations;
    });

  always = value: "${toString value}x60";
  # Differs from 10m until 40m.
  during = normal: value: "${toString normal}x9 ${toString value}x29 ${toString normal}x20";
  failed = during 1 0;
  whileDiffering = minutes: firing: {
    "${toString (minutes + 9)}m" = [];
    "${toString (minutes + 10)}m" = firing;
    "39m" = firing;
    "40m" = [];
  };

  aof = {
    alert,
    status,
    unrelated,
  }: let
    enabled = machine: value: sample "aof_enabled" machine {} (always value);
  in
    scenario {
      inherit alert;
      input = [
        (enabled "failing" 1)
        (sample status "failing" {} failed)
        (enabled "brief" 1)
        (sample status "brief" {} "1x9 0x3 1x50")
        (enabled "disabled" 0)
        (sample status "disabled" {} failed)
        (sample status "unknown" {} failed)
        (enabled "unrelated" 1)
        (sample status "unrelated" {} (always 1))
        (sample unrelated "unrelated" {} failed)
      ];
      at = whileDiffering 5 (fires alert ["failing"]);
    };
  writeStatus = "aof_last_write_status";
  rewriteStatus = "aof_last_bgrewrite_status";

  linkDown = let
    alert = "IdrValkeyReplicationLinkDown";
    link = machine: master_host: sample "master_link_up" machine {inherit master_host;};
  in
    scenario {
      inherit alert;
      input = [
        (link "replica" "a" failed)
        # Another primary does not start the wait again.
        (link "repointed" "a" "1x9 0x1 stale")
        (link "repointed" "b" "_x12 0x27 1x20")
        (link "brief" "a" "1x9 0x3 1x50")
        # A primary has no link.
        (link "promoted" "a" "1x9 0x2 stale")
      ];
      at = whileDiffering 5 (fires alert ["replica" "repointed"]);
    };

  # Counters that increase every minute from 11m until 40m, so that the third
  # event is at 13m.
  climb = "1+1x29 30x30";
  steady = "0x10 ${climb}";
  repeated = {
    alert,
    metric,
    labels ? {},
    others ? [],
    alsoFiring ? [],
  }: let
    count = machine: sample metric machine labels;
  in
    scenario {
      inherit alert;
      input =
        [
          (count "steady" steady)
          (count "restarted" "100x10 ${climb}")
          # Two in ten minutes.
          (count "few" "0+0.2x70")
          (count "burst" "0x10 20x60")
        ]
        ++ others;
      at = let
        firing = fires alert (["steady" "restarted"] ++ alsoFiring);
      in {
        # The burst is still in the range.
        "19m" = [];
        "27m" = [];
        "28m" = firing;
        "40m" = firing;
        "50m" = [];
      };
    };

  connectionsRejected = let
    metric = "rejected_connections_total";
    rejected = machine: sample metric machine {};
    scrapeError = sample "exporter_last_scrape_error";
    full = {err = "ERR max number of clients reached";};
    # From 13m until 40m, like the repeated increases.
    saturated = "_x13 1x27 stale";
  in
    repeated {
      alert = "IdrValkeyConnectionsRejected";
      inherit metric;
      others = [
        # The counter is absent while the exporter is refused.
        (rejected "saturated" "0x12 stale _x27 30x20")
        (scrapeError "saturated" {err = "";} "0x12 stale _x27 0x20")
        (scrapeError "saturated" full saturated)
        # Losing the counter does not start the wait again.
        (rejected "worsening" "0x10 1+1x9 stale")
        (scrapeError "worsening" full "_x21 1x19 stale")
        (scrapeError "relabelled" (relabelled full) saturated)

        (rejected "recovered" "0x12 stale _x7 30x40")
        (scrapeError "recovered" full "_x13 1x7 stale")
        # The operator's label says otherwise.
        (scrapeError "disguised" (full // {exported_err = "ERR";}) saturated)
        (scrapeError "other-error" {err = "dial tcp: connection refused";} saturated)
      ];
      alsoFiring = ["saturated" "worsening" "relabelled"];
    };

  outOfMemory = let
    errors = sample "errors_total";
    oom = {err = "OOM";};
  in
    repeated {
      alert = "IdrValkeyOutOfMemory";
      metric = "errors_total";
      labels = oom;
      others = [
        # The first error creates the series.
        (errors "created" oom "_x10 ${climb}")
        (errors "relabelled" (relabelled oom) steady)
        # The operator's label says otherwise.
        (errors "disguised" (oom // {exported_err = "ERR";}) steady)
        (errors "other-error" {err = "ERR";} steady)
        (sample "evicted_keys_total" "evicting" {} steady)
      ];
      alsoFiring = ["created" "relabelled"];
    };

  memoryHigh = let
    alert = "IdrValkeyMemoryHigh";
    primary = {
      role = "master";
      maxmemory_policy = "noeviction";
    };
    info = machine: labels: sample "instance_info" machine ({run_id = "a";} // labels);
    used = machine: sample "memory_used_bytes" machine {};
    uncounted = machine: sample "mem_not_counted_for_eviction_bytes" machine {} (always 50);
    limit = machine: value: sample "memory_max_bytes" machine {} (always value);
    memory = machine: [(used machine (during 100 901)) (uncounted machine) (limit machine 1000)];
    server = machine: labels: [(info machine labels (always 1))] ++ memory machine;
  in
    scenario {
      inherit alert;
      input = lib.concatLists [
        (server "primary" primary)
        (server "relabelled" (relabelled primary))
        # The operator has a label of only one of the names.
        (server "relabelled-role" (primary // relabelled {inherit (primary) role;}))
        # A restart does not start the wait again.
        [
          (info "restarted" primary "1x19 stale")
          (info "restarted" (primary // {run_id = "b";}) "_x20 1x40")
        ]
        (memory "restarted")

        (server "replica" (primary // {role = "slave";}))
        (server "cache" (primary // {maxmemory_policy = "allkeys-lru";}))
        # The operator's labels say otherwise.
        (server "disguised-replica" (primary // {exported_role = "slave";}))
        (server "disguised-cache" (primary // {exported_maxmemory_policy = "allkeys-lru";}))
        # Exactly 85% without what does not count.
        [(info "tolerated" primary (always 1)) (used "tolerated" (always 900)) (uncounted "tolerated") (limit "tolerated" 1000)]
        [(info "unlimited" primary (always 1)) (used "unlimited" (always 901)) (uncounted "unlimited") (limit "unlimited" 0)]
        # Each lacks one of the metrics.
        (memory "without-info")
        [(info "without-limit" primary (always 1)) (used "without-limit" (always 901)) (uncounted "without-limit")]
        [(info "without-uncounted" primary (always 1)) (used "without-uncounted" (always 901)) (limit "without-uncounted" 1000)]
      ];
      at = whileDiffering 15 (fires alert ["primary" "relabelled" "relabelled-role" "restarted"]);
    };
in {
  _class = "service";
  config.idr.telemetry.alerts.idr-valkey-operations.tests = [
    (aof {
      alert = "IdrValkeyAofWriteFailed";
      status = writeStatus;
      unrelated = rewriteStatus;
    })
    (aof {
      alert = "IdrValkeyAofRewriteFailed";
      status = rewriteStatus;
      unrelated = writeStatus;
    })
    linkDown
    connectionsRejected
    memoryHigh
    outOfMemory
  ];
}
