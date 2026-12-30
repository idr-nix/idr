_: {
  config,
  lib,
  ...
}: let
  cfg = config.idr.niks3;
  mesh = config.idr.mesh;
  inherit (config.idr.telemetry) collecting;
  unit = config.systemd.unitName;
  own = ''source=${builtins.toJSON unit},endpoint="niks3"'';
  server = "niks3 {{ $labels.source }} on {{ $labels.machine }}";
  defaults = lib.mapAttrsRecursive (_: lib.mkDefault);
  # The server's label is exported_<label> if the operator's telemetry labels
  # have one of its name. `matchers` takes the name, `query` the name and the
  # selector.
  either = label: matchers: query:
    lib.concatStringsSep " or " [
      (query label ''exported_${label}="",${matchers label}'')
      (query "exported_${label}" ''exported_${label}!="",${matchers "exported_${label}"}'')
    ];
  byRoute = "sum by (machine, source, route, exported_route)";
  route = "{{ or $labels.exported_route $labels.route }}";

  # Replicas share the database, and one of them collects garbage for all.
  # Sources of one name can be different caches, so the mesh ID tells them apart.
  cache =
    if mesh.enable
    then {
      group = "-${mesh.id}";
      selector = ''idr_niks3_cache="${mesh.id}",endpoint="niks3"'';
      collector = ''idr_niks3_cache="${mesh.id}",endpoint="niks3"'';
      by = "by (idr_niks3_cache)";
      name = "The niks3 cache ${unit} with mesh ID ${mesh.id}";
    }
    else {
      group = "";
      selector = ''${own},idr_niks3_cache=""'';
      collector = ''${own},idr_niks3_cache="",idr_niks3_gc="daily"'';
      by = "by (machine, source)";
      name = server;
    };
  # The time between the runs of any other calendar is unknown here.
  daily = cfg.gc.enable && cfg.gc.schedule == "daily" && cfg.gc.randomizedDelaySec <= 6 * 3600;
in {
  _class = "service";
  key = toString ./alerts.nix;
  config.idr.telemetry = {
    labels = lib.mkIf collecting (
      if mesh.enable
      then {idr_niks3_cache = mesh.id;}
      # Another machine's source of this name can collect on another calendar.
      else lib.optionalAttrs daily {idr_niks3_gc = "daily";}
    );
    # A ruler takes a group of one name only if every machine with the source
    # declares it alike. What depends on the configuration has its own group.
    alerts = lib.mkIf collecting {
      idr-niks3.rules = defaults {
        IdrNiks3RequestsFailing = let
          requests = status: "${byRoute} (${either "route" (label: ''${label}!~"GET /(health|healthz|readyz|metrics)"'') (_: routes:
              either "status" (label: "${label}${status}") (_: statuses: "increase(niks3_http_requests_total{${own},${routes},${statuses}}[10m])"))})";
          # The server answers 429 when S3 throttles it.
          failed = requests ''=~"5..|429"'';
        in {
          # Per route, and without the 404s of lookups in the read proxy, so
          # that healthy traffic does not hide failures.
          expr = ''
            ${failed} / ${requests ''=~"[1235]..|429"''} > 0.05
            and ${failed} >= 5
          '';
          for = "15m";
          annotations.summary = "${server} answers {{ $value | humanizePercentage }} of the requests to ${route} with a server error or 429 for S3 throttling, not counting other client errors.";
        };
        IdrNiks3RequestsSlow = let
          # Without the farm's stream, commits, which have their own alert, and
          # requests whose work in S3 or the database grows with their size.
          interactive = label: ''${label}=~"[A-Z]+ /api/.+",${label}!~"POST /api/(farm/lead|multipart/complete|(pushes|pending_closures)(/.+/complete)?)|DELETE /api/pending_closures"'';
          requests = series: matchers: "${byRoute} (${either "route" interactive (_: routes: "increase(niks3_http_request_duration_seconds_${series}{${own},${routes}${matchers}}[15m])")})";
          # Prometheus 3 stores the server's le="5" as "5.0".
          fast = requests "bucket" '',le=~"5([.]0)?"'';
          all = requests "count" "";
        in {
          expr = ''
            ${fast} / ${all} < 0.9
            and ${all} >= 20
          '';
          for = "15m";
          annotations.summary = "${server} takes more than 5 seconds for a tenth of the requests to ${route}.";
        };
        IdrNiks3DatabasePoolExhausted = {
          # Both are 0 until the first refresh, and no comparison with 0 / 0
          # is true.
          expr = "niks3_db_connections_in_use{${own}} / niks3_db_connections_max{${own}} >= 1";
          for = "10m";
          annotations.summary = "${server} has used every connection of its database pool for 10 minutes. Requests wait for a free one.";
        };
        IdrNiks3CommitsSlow = {
          # Clients give up on a response after one minute.
          expr = ''
            increase(niks3_commit_duration_seconds_sum{${own}}[30m]) / increase(niks3_commit_duration_seconds_count{${own}}[30m]) > 30
            and increase(niks3_commit_duration_seconds_count{${own}}[30m]) >= 3
          '';
          for = "10m";
          annotations.summary = "${server} takes {{ $value | humanizeDuration }} on average to commit a push. Clients give up after one minute.";
        };
        IdrNiks3GarbageCollectionFailed = {
          # The counter appears with its first failure, which increase() does
          # not count. Successful scrapes before it then lack the counter,
          # unlike those of one that was there when monitoring began. The
          # offset waits for all samples of a scrape. `label` is the server's
          # own, and `up` has the counter's other labels.
          expr = either "result" (label: ''${label}="failed"'') (label: selector: let
            counter = "niks3_gc_runs_total{${own},${selector}}";
          in ''
            increase(${counter}[1h]) > 0
            or (
              ${counter} > 0
              and count_over_time(${counter}[1h] offset 1m)
                < ignoring (${label}) group_left ()
                sum_over_time(up{${own},${label}=""}[1h] offset 1m)
            )
          '');
          annotations.summary = "Garbage collection of ${server} failed in the last hour.";
        };
        IdrNiks3GarbageCollectionSlow = {
          expr = "increase(niks3_gc_duration_seconds_sum{${own}}[1h]) / increase(niks3_gc_duration_seconds_count{${own}}[1h]) > 2 * 3600";
          annotations.summary = "Garbage collection of ${server} took {{ $value | humanizeDuration }}.";
        };
        # A size limit skips paths by design.
        IdrNiks3UploadsSkipped = {
          enable = false;
          expr = "increase(niks3_upload_skipped_paths_total{${own}}[1h]) > 0";
          labels.severity = "info";
          annotations.summary = "Clients of ${server} skipped store paths above its size limit in the last hour.";
        };
      };

      "idr-niks3-uploads${cache.group}".rules = defaults {
        IdrNiks3UploadsStuck = let
          pending = "niks3_pending_closures{${cache.selector}}";
        in {
          # Abandoned uploads stay pending until garbage collection, so a
          # number that does not grow tells nothing. One cancelled CI run can
          # leave many, but raises the difference for only an hour, so the
          # longer wait takes continued growth. Every replica reports the
          # whole database's number, but only its own commits.
          expr = ''
            max ${cache.by} (${pending}) - max ${cache.by} (${pending} offset 1h) >= 10
            and sum ${cache.by} (increase(niks3_commit_duration_seconds_count{${cache.selector}}[1h])) == 0
          '';
          for = "2h";
          annotations.summary = "${cache.name} has {{ $value }} more pending uploads than an hour ago and commits none. Their number has kept growing for at least two hours.";
        };
      };

      "idr-niks3-gc${cache.group}" = lib.mkIf daily {
        rules = defaults {
          IdrNiks3GarbageCollectionOverdue = {
            # True except in the five minutes after a success, which start the
            # wait again. The wait thus measures the time since the last
            # success, although a restarted server reports 0 until its next
            # run, and gives a new cache as long for its first one. The range
            # bridges short gaps between scrapes, which would also restart it.
            expr = "max ${cache.by} (max_over_time(niks3_gc_last_run_timestamp_seconds{${cache.collector}}[5m])) < time() - 300";
            for = "36h";
            annotations.summary = "${cache.name} is overdue for its daily garbage collection. No run has succeeded for at least 36 hours.";
          };
        };
      };

      idr-niks3-logs = {
        language = "logql";
        rules = defaults {
          IdrNiks3InventoryRefreshFailing = {
            # The server tries once a minute and keeps its last values.
            expr = ''sum by (machine, source) (count_over_time({source=${builtins.toJSON unit},job="journal"} |= "failed to refresh inventory metrics" [10m])) >= 5'';
            for = "5m";
            annotations.summary = "${server} keeps failing to read its inventory from the database. Its metrics of objects and pending uploads are out of date.";
          };
        };
      };
    };
  };
}
