let
  host = ''source="host",endpoint="node"'';
  # Alloy prefixes a metric label with exported_ when a host label takes its name.
  writable = ''
    (node_filesystem_readonly{${host},exported_fstype="",fstype!~"tmpfs|ramfs"}
     or node_filesystem_readonly{${host},exported_fstype!="",exported_fstype!~"tmpfs|ramfs"}) == 0'';
  capacity = available: total: threshold: resource: {
    expr = ''
      node_filesystem_${available}{${host}} / (node_filesystem_${total}{${host}} > 0) < ${threshold}
      and ${writable}
    '';
    # The sink compares defaults with the durations telemetry renders in seconds.
    for = "900s";
    annotations.summary = "{{ or $labels.exported_mountpoint $labels.mountpoint }} on {{ $labels.machine }} has {{ $value | humanizePercentage }} of its ${resource} available.";
  };
  pressure = metric: threshold: for: resource: {
    expr = ''rate(node_pressure_${metric}_stalled_seconds_total{${host}}[5m]) > ${threshold}'';
    inherit for;
    annotations.summary = "${resource} pressure stalled all active tasks on {{ $labels.machine }} for {{ $value | humanizePercentage }} of the time.";
  };
  # The others can fail on a healthy machine that lacks what they read.
  required = ''"cpu|meminfo|filesystem|vmstat"'';
in {
  idr-collectors.IdrHostCollectorFailed = {
    expr = ''
      node_scrape_collector_success{${host},exported_collector="",collector=~${required}} == 0
      or node_scrape_collector_success{${host},exported_collector=~${required}} == 0
    '';
    for = "600s";
    annotations.summary = "The {{ or $labels.exported_collector $labels.collector }} collector of node metrics on {{ $labels.machine }} keeps failing.";
  };
  idr-filesystem = {
    IdrFilesystemSpaceLow = capacity "avail_bytes" "size_bytes" "0.15" "space";
    IdrFilesystemInodesLow = capacity "files_free" "files" "0.05" "inodes";
    IdrFilesystemStatsUnavailable = {
      # Alloy may never have had access to a mount, so only one that it read
      # before counts. The alert's own series remembers that once the last
      # success leaves the range. Naming the labels to match keeps labels that
      # an operator adds to the alert out of the comparison.
      expr = ''
        node_filesystem_device_error{${host}} == 1
        and on (machine, device, exported_device, fstype, exported_fstype, mountpoint, exported_mountpoint) (
          min_over_time(node_filesystem_device_error{${host}}[30m]) == 0
          or count_over_time(ALERTS{alertname="IdrFilesystemStatsUnavailable"}[30m])
        )
      '';
      for = "600s";
      annotations.summary = "Alloy can no longer read the filesystem statistics of {{ or $labels.exported_mountpoint $labels.mountpoint }} on {{ $labels.machine }}.";
    };
  };
  idr-io.IdrHostIoPressure = pressure "io" "0.20" "900s" "I/O";
  idr-memory = {
    IdrHostMemoryPressure = pressure "memory" "0.10" "600s" "Memory";
    IdrHostOomKill = {
      expr = ''increase(node_vmstat_oom_kill{${host}}[10m]) > 0'';
      annotations.summary = "The kernel on {{ $labels.machine }} killed a process to free memory.";
    };
  };
  idr-zfs.IdrZfsPoolUnhealthy = {
    expr = ''
      node_zfs_zpool_state{${host},exported_state="",state!="online"} == 1
      or node_zfs_zpool_state{${host},exported_state!="",exported_state!="online"} == 1
    '';
    annotations.summary = "ZFS pool {{ or $labels.exported_zpool $labels.zpool }} on {{ $labels.machine }} is {{ or $labels.exported_state $labels.state }}.";
  };
}
