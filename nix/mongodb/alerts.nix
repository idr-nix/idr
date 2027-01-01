# The default alerts on the metrics of MongoDB's exporter.
{
  lib,
  unit,
  # Whether the exporter reports the status of a replica set.
  replicaSet,
  # The seconds that the member stays behind the primary on purpose, or 0.
  delay,
}: let
  inherit (import ../telemetry/promql.nix {inherit lib;}) value;
  own = ''source=${builtins.toJSON unit},endpoint="mongodb"'';
  server = "MongoDB {{ $labels.source }} on {{ $labels.machine }}";
  defaults = lib.mapAttrsRecursive (_: lib.mkDefault);
  byInstance = "by (machine, source)";
  # The fields of each member in the status that the reporting one sees. Those
  # of one member have the same labels.
  members = field: "mongodb_members_${field}{${own}}";
  delayed = replicaSet && delay > 0;
  delayLabel.idr_mongodb_delay_seconds = toString delay;
  # Each secondary reports itself alone, so that one alert tells of it and its
  # own label selects the rule. The times are those of the last applied
  # operations, in milliseconds. An idle primary's stands still or advances
  # with the secondaries'.
  lagging = label: allowance: {
    expr = ''
      (
        max ${byInstance} (${members "optimeDate"} > 0 and ${members "state"} == 1 and ${members "health"} == 1)
        - max ${byInstance} (
          ${members "optimeDate"} > 0
          and ${members "state"} == 2
          and mongodb_members_self{${own},idr_mongodb_delay_seconds="${label}"} == 1
        )
      ) / 1000${allowance} > 60
    '';
    for = "10m";
  };
in {
  labels = lib.optionalAttrs delayed delayLabel;
  # A ruler takes a group of one name only if every machine with the source
  # declares it alike. What only replica sets report has its own group, and so
  # has each delay.
  alerts =
    {
      idr-mongodb.rules = defaults {
        IdrMongodbUnreachable = {
          # Without the exporter's other labels, which change with the state.
          expr = "max ${byInstance} (mongodb_up{${own}}) == 0";
          for = "5m";
          annotations.summary = "The exporter of ${server} cannot connect or log in to it.";
        };
      };
    }
    // lib.optionalAttrs replicaSet {
      idr-mongodb-replica-set.rules = defaults {
        IdrMongodbPrimaryMissing = {
          # Only a member that reports the set's status can miss a primary.
          expr = ''
            count ${byInstance} (${members "state"})
            unless count ${byInstance} (${members "state"} == 1 and ${members "health"} == 1)
          '';
          for = "5m";
          annotations.summary = "${server} has seen no healthy primary in its replica set for 5 minutes. Without a primary, the set takes no writes.";
        };
        IdrMongodbMemberUnhealthy = {
          # Healthy are a primary (1), a secondary (2) and an arbiter (7). A
          # new member (5) can take hours to copy the data.
          expr = ''
            max by (machine, source, member_idx, exported_member_idx) (
              ${members "health"} == 0
              or ${members "state"} != 1 != 2 != 5 != 7
            )
          '';
          for = "10m";
          annotations.summary = "${server} has seen the replica set member ${value "member_idx"} down or in an unhealthy state for 10 minutes.";
        };
        IdrMongodbReplicationLagging =
          lagging "" ""
          // {
            annotations.summary = "The secondary ${server} is {{ $value | humanizeDuration }} behind the primary of its replica set. Its reads are stale, and it can need a new copy of the data if it falls behind the primary's oplog.";
          };
      };
    }
    // lib.optionalAttrs delayed {
      "idr-mongodb-delayed-${toString delay}".rules = defaults {
        IdrMongodbReplicationLagging =
          lagging (toString delay) " - ${toString delay}"
          // {
            # promtool takes rules of one name and the same labels for
            # duplicates, whatever their expressions.
            labels = delayLabel;
            annotations.summary = "The delayed secondary ${server} is {{ $value | humanizeDuration }} further behind the primary of its replica set than its delay of ${toString delay} seconds. It can need a new copy of the data if it falls behind the primary's oplog.";
          };
      };
    };
}
