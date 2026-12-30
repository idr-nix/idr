top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (config.idr) mesh telemetry;
  cfg = config.idr.clamav;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  runtime = "${cfg.instance}-metrics";
  updates = cfg.feed.settings != null;
  # clamd enables these commands by default. A value that Nix cannot read, such
  # as a secret, counts as disabled, so that no probe or alert relies on it.
  enabled = name: let
    value = cfg.settings.${name} or null;
  in
    lib.elem (
      if lib.isString value
      then lib.toLower value
      else value
    ) [null [] true 1 "1" "yes" "true"];
  runs = "freshclam-runs.json";
  # Adds the update that just ended to the totals of the earlier ones.
  record = pkgs.writers.writeNu "clamav-feed-record" ''
    let unit = ^${lib.getExe' systemdPackage "systemctl"} show --property=ExecMainStartTimestampMonotonic,ExecMainExitTimestampMonotonic,CPUUsageNSec ${builtins.toJSON "${unit}-freshclam.service"}
      | lines
      | parse "{name}={value}"
      | transpose --header-row --as-record
      | into int ExecMainStartTimestampMonotonic ExecMainExitTimestampMonotonic CPUUsageNSec
    let result = if $env.SERVICE_RESULT != "success" {
      "failed"
    } else if $env.EXIT_STATUS == "1" {
      "updated"
    } else {
      "current"
    }

    cd $env.STATE_DIRECTORY
    let previous = try { open ${runs} }
    let totals = if $previous.version? == 1 { $previous } else {
      {results: {updated: 0, current: 0, failed: 0}, cpu: 0}
    }
    {
      version: 1
      results: ($totals.results | update $result {|results| ($results | get $result) + 1 })
      cpu: ($totals.cpu + $unit.CPUUsageNSec / 1e9)
      duration: (($unit.ExecMainExitTimestampMonotonic - $unit.ExecMainStartTimestampMonotonic) / 1e6)
    } | to json | save --force ${runs}.new
    mv --force ${runs}.new ${runs}
  '';
  read = pkgs.writers.writeNu "clamav-metrics" ''
    def ask [command: string] {
      # STATS contains paths of scanned files, which need not be UTF-8.
      $"n($command)\n"
        | ^${lib.getExe' pkgs.netcat-openbsd "nc"} -U -w 10 $env.CLAMD_SOCKET
        | complete
        | get stdout
        | into binary
        | decode utf-8
    }

    def gauge [name: string, value: any, labels: string = ""] {
      $"# TYPE ($name) gauge\n($name)($labels) ($value)"
    }

    def counter [name: string, samples: list] {
      [$"# TYPE ($name) counter" ...($samples | each {|sample| $"($name)($sample)" })] | str join "\n"
    }

    def bytes [mebibytes: string] {
      ($mebibytes | into float) * 1048576 | math round
    }

    cd $env.RUNTIME_DIRECTORY
    loop {
      # clamd answers PING and VERSION without a scan thread, but STATS needs one.
      let up = (ask PING | str trim) == "PONG"
      let version = if $up and ${lib.boolToString (enabled "EnableVersionCommand")} { ask VERSION } else { "" }
      let stats = if $up and ${lib.boolToString (enabled "EnableStatsCommand")} { ask STATS } else { "" }

      let info = $version
        | parse --regex '^ClamAV (?<version>[\w.+-]+)'
        | each {|row| gauge idr_clamav_info 1 $"{version=\"($row.version)\"}" }
      # Absent when only custom signatures are loaded. clamd runs in UTC.
      let database = $version
        | parse --regex '^ClamAV [^/\s]+/(?<number>\d+)/(?<built>[^\r\n]+)'
        | each {|row|
          let built = $"($row.built) +0000"
            | into datetime --format "%a %b %e %H:%M:%S %Y %z"
            | format date "%s"
          [
            (gauge idr_clamav_database_version $row.number)
            (gauge idr_clamav_database_timestamp_seconds $built)
          ]
        }
        | flatten
      # A scanned file's name can imitate these lines. The names come after the
      # first THREADS line and before the MEMSTATS line that precedes END.
      let threads = $stats
        | parse --regex 'THREADS: live (?<live>\d+)\s+idle (?<idle>\d+) max (?<max>\d+) idle-timeout \d+\s+QUEUE: (?<queue>\d+) items'
        | first 1
        | each {|row| [
          (gauge idr_clamav_threads_live $row.live)
          (gauge idr_clamav_threads_idle $row.idle)
          (gauge idr_clamav_threads_max $row.max)
          (gauge idr_clamav_queue_items $row.queue)
        ] }
        | flatten
      let memory = $stats
        | parse --regex 'MEMSTATS: [^\n]* pools_used (?<used>[\d.]+)M pools_total (?<total>[\d.]+)M\nEND\s*\z'
        | each {|row| [
          (gauge idr_clamav_pools_used_bytes (bytes $row.used))
          (gauge idr_clamav_pools_total_bytes (bytes $row.total))
        ] }
        | flatten
      let feed = if "FEED_STATE" in $env {
        # Zero stands for no successful check yet.
        let success = try { ls $"($env.FEED_STATE)/freshclam-success" | first | get modified | format date "%s" } catch { "0" }
        let runs = try { open $"($env.FEED_STATE)/${runs}" }
        let updates = if $runs.version? == 1 { [
          (counter idr_clamav_feed_runs_total ($runs.results | items {|result, count| $"{result=\"($result)\"} ($count)" }))
          (counter idr_clamav_feed_cpu_seconds_total [$" ($runs.cpu)"])
          (gauge idr_clamav_feed_duration_seconds $runs.duration)
        ] } else { [] }
        [(gauge idr_clamav_feed_success_timestamp_seconds $success) ...$updates]
      } else { [] }

      [(gauge idr_clamav_up ($up | into int)) $info $database $threads $memory $feed]
        | flatten
        | str join "\n"
        | $"($in)\n"
        | save --force clamav.new
      mv --force clamav.new clamav.prom
      sleep 30sec
    }
  '';
  own = ''source=${builtins.toJSON unit},endpoint="files"'';
  server = "ClamAV {{ $labels.source }} on {{ $labels.machine }}";
  active = "up{${own}}" + lib.optionalString mesh.singleton.enable " unless on (machine) idr_mesh_workload_active{source=\"idr-mesh\",workload=${builtins.toJSON unit}} == 0";
  fresh = ''time() - node_textfile_mtime_seconds{${own},file=~"(.*/)?clamav[.]prom"} < 120'';
  alerts =
    {
      IdrClamavUnavailable = {
        expr = "(${active}) unless on (machine, source) (${fresh} and on (machine, source) idr_clamav_up{${own}} == 1)";
        for = "5m";
        annotations.summary = "${server} does not answer or lacks fresh metrics.";
      };
    }
    // lib.optionalAttrs (enabled "EnableStatsCommand") {
      IdrClamavSaturated = {
        # Without a free thread, STATS times out and the queue is missing.
        expr = "idr_clamav_queue_items{${own}} > 0 or (idr_clamav_up{${own}} == 1 unless on (machine, source) idr_clamav_queue_items{${own}})";
        for = "10m";
        annotations.summary = "Scans on ${server} keep waiting for a free thread.";
      };
    }
    // lib.optionalAttrs updates {
      IdrClamavUpdatesFailing = {
        expr = "time() - idr_clamav_feed_success_timestamp_seconds{${own}} > 86400";
        # Leaves a new or long stopped machine time for its first check.
        for = "6h";
        annotations.summary = "${server} has had no successful signature update check for over a day.";
      };
      IdrClamavUpdatesSlow = {
        expr = "idr_clamav_feed_duration_seconds{${own}} > 600";
        annotations.summary = "The last signature update check of ${server} took over ten minutes.";
      };
    }
    // lib.optionalAttrs (enabled "EnableVersionCommand") {
      # A seed ages without FreshClam too.
      IdrClamavSignaturesStale = {
        expr = "time() - idr_clamav_database_timestamp_seconds{${own}} > 7 * 86400";
        for = "1h";
        annotations.summary = "The official signatures loaded by ${server} are over seven days old.";
      };
    };
in {
  _class = "service";
  key = toString ./telemetry.nix;
  config = lib.mkIf telemetry.collecting {
    idr.mesh.units = lib.optional mesh.enable "metrics";
    idr.network.units = lib.optional (!mesh.enable) "metrics";
    systemd.services = lib.mkMerge [
      # An offline scanner has no freshclam unit. Collect after clamd is notified.
      (lib.mkIf updates {freshclam.serviceConfig.ExecStopPost = lib.mkAfter ["-${record}"];})
      {
        metrics = {
          description = "Collect ClamAV metrics for ${unit}";
          wantedBy = lib.optional (!mesh.enable) "${unit}.service";
          after = ["${unit}.service"];
          partOf = ["${unit}.service"];
          environment =
            {CLAMD_SOCKET = cfg.socket;}
            // lib.optionalAttrs updates {FEED_STATE = "/var/lib/${cfg.instance}";};
          serviceConfig =
            {
              # The same dynamic user as clamd, whose socket may admit only its owner.
              DynamicUser = true;
              User = cfg.instance;
              RuntimeDirectory = runtime;
              RestrictAddressFamilies = ["AF_UNIX"];
              ExecStart = read;
              Restart = "on-failure";
              RestartSec = 5;
            }
            // lib.optionalAttrs updates {
              StateDirectory = "${cfg.instance}::ro";
              StateDirectoryMode = "0700";
            };
        };
      }
    ];
    idr.telemetry = {
      metrics.clamav = {
        format = "prometheus";
        file = "/run/${runtime}/clamav.prom";
      };
      alerts = {
        idr-clamav.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
        idr-clamav-logs = {
          language = "logql";
          rules.IdrClamavReloadFailed = lib.mapAttrsRecursive (_: lib.mkDefault) {
            expr = ''sum by (machine, source) (count_over_time({source=${builtins.toJSON unit}} |= "keeping the previous instance" [1h])) > 0'';
            annotations.summary = "${server} failed to load changed signatures and still scans with the previous ones.";
          };
        };
      };
    };
  };
}
