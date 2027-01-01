# The default alerts on the persistence, replication and capacity of a Valkey
# server. A ruler takes a group of one name only if every machine with the
# source declares it alike, so the rules read the server's role and settings
# from its metrics. Only the exporter's namespace, in `prefix`, varies them.
{
  lib,
  unit,
  prefix,
}: let
  inherit (import ../telemetry/promql.nix {inherit lib;}) either;
  server = "Valkey {{ $labels.source }} on {{ $labels.machine }}";
  select = metric: matchers: ''${prefix}${metric}{source=${builtins.toJSON unit},endpoint="valkey"${matchers}}'';
  # Without the exporter's other labels, which change with restarts and
  # failovers.
  perServer = aggregation: selected: "${aggregation} by (machine, source) (${selected})";
  latest = metric: perServer "max" (select metric "");

  aofFailed = status: {
    expr = "${latest status} == 0 and ${latest "aof_enabled"} == 1";
    for = "5m";
  };
  # Longer than the window, so that a single burst does not alert.
  repeated = increases: {
    expr = "${perServer "sum" increases} >= 3";
    for = "15m";
  };
  increase = metric: matchers: "increase(${select metric matchers}[10m])";

  # Replicas ignore maxmemory by default, and other policies evict keys.
  refusesWritesWhenFull = perServer "max" (
    either "role" (label: ''${label}="master"'') (role:
      either "maxmemory_policy" (label: ''${label}="noeviction"'') (policy:
        select "instance_info" ",${role},${policy}"))
  );

  # With every slot taken, Valkey refuses the exporter too, and the counter of
  # rejected connections is absent.
  refusesExporter = "${perServer "max" (
    either "err" (label: ''${label}="ERR max number of clients reached"'') (err:
      select "exporter_last_scrape_error" ",${err}")
  )} == 1";
in {
  IdrValkeyAofWriteFailed =
    aofFailed "aof_last_write_status"
    // {
      annotations.summary = "${server} failed its last write to the append-only file and may refuse writes. Check its journal, free disk space and storage health.";
    };
  IdrValkeyAofRewriteFailed =
    aofFailed "aof_last_bgrewrite_status"
    // {
      annotations.summary = "${server} failed its last rewrite of the append-only file, which can keep growing. Check its journal, free disk space and memory.";
    };
  IdrValkeyReplicationLinkDown = {
    expr = "${latest "master_link_up"} == 0";
    for = "5m";
    annotations.summary = "The replica ${server} has no working replication link to its primary, and its data may be stale. Check the primary, the network between them and both journals. A long initial copy also keeps the link down.";
  };
  IdrValkeyConnectionsRejected = let
    counted = repeated (increase "rejected_connections_total" "");
  in
    counted
    // {
      expr = "${counted.expr} or ${refusesExporter}";
      annotations.summary = "${server} keeps rejecting connections at its client limit. Look for clients that leak connections, or raise maxclients and the file descriptor limit.";
    };
  IdrValkeyMemoryHigh = {
    # What Valkey compares with maxmemory leaves out the buffers of replicas
    # and the append-only file.
    expr = ''
      (${latest "memory_used_bytes"} - ${latest "mem_not_counted_for_eviction_bytes"})
        / (${latest "memory_max_bytes"} > 0) > 0.85
      and ${refusesWritesWhenFull}
    '';
    for = "15m";
    annotations.summary = "${server} uses more than 85% of maxmemory and refuses writes that need memory once it is full, as it evicts no keys. Check its memory use and growth, the eviction policy and the machine's available RAM before adjusting maxmemory.";
  };
  IdrValkeyOutOfMemory =
    repeated (either "err" (label: ''${label}="OOM"'') (err: increase "errors_total" ",${err}"))
    // {
      annotations.summary = "${server} keeps rejecting commands because it is out of memory. Check its memory use and growth, the eviction policy and the machine's available RAM before adjusting maxmemory.";
    };
}
