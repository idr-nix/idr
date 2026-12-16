lib: {
  default = ports: "http://127.0.0.1:${toString (lib.findFirst (port: !lib.elem port ports) null [2381 2382 2383])}";
  # Only this member can report its own election.
  local = instance: let
    urls = instance.settings.listen-metrics-urls or "";
  in
    lib.findFirst (url: builtins.match "http://127[.]0[.]0[.]1:[0-9]+" url != null) "" (lib.splitString "," (
      if lib.isString urls
      then urls
      else ""
    ));
  # The alerts of one member, whose source is the name of its unit.
  alerts = unit: let
    source = "source=${builtins.toJSON unit}";
    own = metric: "${metric}{${source}}";
    synced = le: ''increase(etcd_disk_wal_fsync_duration_seconds_bucket{${source},le="${le}"}[5m])'';
    subject = "etcd member {{ $labels.source }} on {{ $labels.machine }}";
  in {
    IdrEtcdDown = {
      expr = ''up{${source},endpoint="etcd"} == 0'';
      for = "5m";
      annotations.summary = "The collector cannot reach ${subject}.";
    };
    IdrEtcdNoLeader = {
      expr = "${own "etcd_server_has_leader"} == 0";
      for = "1m";
      annotations.summary = "The ${subject} has no leader, so its cluster takes no writes through it.";
    };
    IdrEtcdLeaderChanges = {
      expr = "increase(${own "etcd_server_leader_changes_seen_total"}[15m]) >= 4";
      for = "5m";
      annotations.summary = "The ${subject} saw {{ $value | humanize }} leader changes in 15 minutes: its disk, its network or its machine is too slow for the election timeout.";
    };
    # The threshold of etcd's own alert for slow WAL syncs.
    IdrEtcdSlowDisk = {
      expr = "histogram_quantile(0.99, rate(${own "etcd_disk_wal_fsync_duration_seconds_bucket"}[5m])) > 0.5";
      for = "10m";
      annotations.summary = "One write in a hundred of ${subject} takes over half a second to reach its disk, which delays every write of its cluster.";
    };
    # A single stall can cost clients their leases without moving the
    # 99th percentile. 8.192 seconds is etcd's last finite bucket.
    IdrEtcdDiskStall = {
      expr = ''${synced "+Inf"} - ignoring(le) ${synced "8.192"} >= 1'';
      annotations.summary = "A log write on ${subject} took over eight seconds to reach disk. Clients may have lost their leases.";
    };
    IdrEtcdLoginRate = {
      expr = ''sum by (machine, source) (rate(grpc_server_handled_total{${source},grpc_method="Authenticate"}[15m])) > 5'';
      for = "15m";
      annotations.summary = "The ${subject} serves {{ $value | humanize }} logins a second, each of which costs it a password hash, as when a client logs in for every request.";
    };
    # The quota counts pages that compaction freed, until a defragmentation.
    IdrEtcdQuotaNear = {
      expr = "${own "etcd_mvcc_db_total_size_in_bytes"} / ${own "etcd_server_quota_backend_bytes"} >= 0.8";
      for = "10m";
      annotations.summary = "The database of ${subject} uses {{ $value | humanizePercentage }} of its quota. At the limit etcd stops accepting writes.";
    };
  };
}
