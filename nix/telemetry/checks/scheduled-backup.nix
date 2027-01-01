# promtool tests of the alerts of ../scheduled-backup.nix, for the same
# arguments. Imported by path.
{
  lib,
  unit,
  prefix,
  product,
  cluster,
} @ arguments: let
  promql = import ./promql.nix {inherit lib;};
  clusterLabel = "idr_${prefix}_cluster";

  # The rules without their priorities.
  resolve = value: let
    content = value.content or value;
  in
    if lib.isAttrs content
    then lib.mapAttrs (_: resolve) content
    else content;
  group = lib.head (lib.attrValues (import ../scheduled-backup.nix arguments));
  rules = resolve group.rules;
  alertOf = kind: "Idr${product}Backup${kind}";

  scenario = args:
    promql.scenario {
      source = unit;
      machine = "m1";
      endpoint = "files";
      ${clusterLabel} = cluster;
      # A label of the operator's, which the alerts do not have.
      environment = "test";
    } (args
      // {
        elsewhere =
          [(labels: labels // {${clusterLabel} = "other";})]
          ++ lib.optional (cluster == null) (labels: labels // {source = "other";});
      });

  # What two members of the cluster report, whose sources have different
  # names. A standalone node does the work of both.
  backup = labels: node: peer: let
    gauges = labels: values:
      lib.mapAttrsToList (name: promql.sample "idr_${prefix}_backup_${name}_timestamp_seconds" labels)
      (lib.genAttrs ["due" "triggered" "started" "completed" "failed"] (_: "0x400") // values);
  in
    if cluster == null
    then gauges labels (node // peer)
    else
      gauges labels node
      ++ gauges (labels
        // {
          source = "${unit}-second";
          machine = "m2";
        })
      peer;

  firing = kind: duration: [
    {
      exp_labels =
        if cluster == null
        then {
          source = unit;
          machine = "m1";
        }
        else {${clusterLabel} = cluster;};
      exp_annotations = lib.mapAttrs (_:
        lib.replaceStrings
        ["{{ $labels.source }}" "{{ $labels.machine }}" "{{ $labels.${clusterLabel} }}" "{{ $value | humanizeDuration }}"]
        [unit "m1" (toString cluster) duration])
      rules.${alertOf kind}.annotations;
    }
  ];

  quiet = kinds: input:
    scenario {
      alert = null;
      inherit input;
      at = {};
    }
    // {
      alert_rule_test = lib.concatMap (kind:
        map (eval_time: {
          inherit eval_time;
          alertname = alertOf kind;
          exp_alerts = [];
        }) ["45m" "120m"])
      kinds;
    };
  all = ["Failed" "Missed" "Slow"];

  # The timers start the backup at 20m, for the first time.
  standby = {triggered = "0x19 1200x400";};
  expecting = standby // {due = "0x19 600x400";};
  # And again at 50m.
  again = {
    triggered = "0x19 1200x29 3000x400";
    due = "0x19 600x29 1800x400";
  };

  # The first run is interrupted at 30m. Another member completes the second.
  interrupted =
    backup {} (expecting
      // {
        started = "0x19 1200x9 0x400";
        failed = "0x29 1200x400";
      })
    {
      inherit (again) triggered;
      completed = "0x54 3000x400";
    };
  failed = scenario {
    alert = alertOf "Failed";
    input = interrupted;
    at = {
      "29m" = [];
      "30m" = firing "Failed" "";
      "54m" = firing "Failed" "";
      "55m" = [];
    };
  };

  # The holder fails at 30m and is gone from 40m. The other member expects the
  # same run, and completes the next one at 60m.
  handedOver =
    backup {} {
      triggered = "0x19 1200x19 stale";
      due = "0x19 600x19 stale";
      started = "0x19 1200x9 0x9 stale";
      completed = "0x39 stale";
      failed = "0x29 1200x9 stale";
    } (again
      // {
        started = "0x49 3000x9 0x400";
        completed = "0x59 3000x400";
      });
  holderGone = scenario {
    alert = alertOf "Failed";
    input = handedOver;
    at = {
      "39m" = firing "Failed" "";
      "46m" = firing "Failed" "";
      "59m" = firing "Failed" "";
      "60m" = [];
      "120m" = [];
    };
  };

  # No member learns whether it holds the lease, until one runs at 70m.
  missed = scenario {
    alert = alertOf "Missed";
    input = backup {} again (again
      // {
        started = "0x69 4200x9 0x400";
        completed = "0x79 3000x400";
      });
    at = {
      "34m" = [];
      "35m" = firing "Missed" "";
      # The next trigger does not interrupt the alert.
      "51m" = firing "Missed" "";
      "69m" = firing "Missed" "";
      "70m" = [];
      "80m" = [];
    };
  };

  slow = scenario {
    alert = alertOf "Slow";
    input = backup {} (expecting
      // {
        started = "0x19 1200x89 0x400";
        completed = "0x109 1200x400";
      })
    standby;
    at = {
      "81m" = [];
      "82m" = firing "Slow" "1h 2m 0s";
      "109m" = firing "Slow" "1h 29m 0s";
      "110m" = [];
    };
  };

  # Without a later trigger, an alert ends after a day.
  expires = kind: values:
    scenario {
      alert = alertOf kind;
      interval = "5m";
      input = backup {} ({
          triggered = "0x3 1200x400";
          due = "0x3 600x400";
        }
        // values) {};
      at = {
        "24h" = firing kind "";
        "25h" = [];
      };
    };
in
  [
    failed
    (quiet ["Missed"] interrupted)
    holderGone
    (quiet ["Missed"] handedOver)
    missed
    slow
    (expires "Failed" {failed = "0x3 1200x400";})
    (expires "Missed" {})
    # The member that completed the backup is gone from 40m. The other never
    # learned who holds the lease.
    (quiet all (backup {} (expecting // {completed = "0x29 1200x9 stale";}) expecting))
    # Every member knows that it does not hold the lease.
    (quiet all (backup {} standby standby))
  ]
  # Metrics of the operator's, beside those of members that no timer started.
  ++ map (values: quiet all (backup {} {} {} ++ backup {endpoint = "operator";} (expecting // values) {})) [
    {}
    {
      started = "0x19 1200x400";
      failed = "0x19 1200x400";
    }
  ]
