# Tests of the alerts on MongoDB's exporter and scheduled backups, as a module
# of its service. promtool runs them while a machine with a collector is built.
{top}: {
  config,
  lib,
  ...
}: let
  promql = import ../telemetry/checks/promql.nix {inherit lib;};
  inherit (promql) sample;
  scenario = promql.scenario own;
  unit = config.systemd.unitName;
  backup = {
    inherit lib unit;
    prefix = "mongodb";
    product = "MongoDB";
    cluster = lib.removeSuffix "::" (top.idr-lib.envoySourceRange config.idr.mesh).address_prefix;
  };
  own = {
    source = unit;
    endpoint = "mongodb";
    machine = "m1";
    rs_nm = "history";
    rs_state = "2";
  };
  fires = labels: summary: {
    exp_labels = {inherit (own) source machine;} // labels;
    exp_annotations = {inherit summary;};
  };
  server = machine: "MongoDB ${unit} on ${machine}";

  # Series over an hour. An event lasts from 10m until 30m, and a changed label
  # ends one series and starts another.
  always = value: "${toString value}x59";
  outside = value: "${toString value}x9 stale _x19 ${toString value}x29";
  during = value: "_x10 ${toString value}x19 stale";
  # The same for an event of four minutes.
  outsideBrief = value: "${toString value}x9 stale _x3 ${toString value}x45";
  duringBrief = value: "_x10 ${toString value}x3 stale";
  # The exporter stops reporting at 10m.
  ending = value: "${toString value}x9 stale";

  role = name: state: health: {inherit name state health;};
  primary = role "PRIMARY" 1 1;
  secondary = role "SECONDARY" 2 1;
  recovering = role "RECOVERING" 3 1;
  copying = role "STARTUP2" 5 1;
  arbiter = role "ARBITER" 7 1;
  down = role "(not reachable/healthy)" 8 0;

  first = {member_idx = "localhost:28017";};
  second = {member_idx = "localhost:28018";};
  third = {member_idx = "localhost:28019";};
  fourth = {member_idx = "localhost:28020";};
  on = machine: labels: labels // {inherit machine;};

  member = labels: role: series: let
    field = name: value: sample "mongodb_members_${name}" (labels // {member_state = role.name;}) (series value);
  in [(field "state" role.state) (field "health" role.health)];
  # The secondary and the arbiter beside the member that a case is about.
  others = machine: series:
    member (on machine second) secondary series ++ member (on machine third) arbiter series;

  unreachable = scenario {
    alert = "IdrMongodbUnreachable";
    input = let
      # The exporter knows the server's role only while it is connected.
      up = machine: sample "mongodb_up" {inherit machine;};
      connected = machine:
        sample "mongodb_up" {
          inherit machine;
          cluster_role = "mongod";
        };
    in [
      (connected "m1" (outside 1))
      (up "m1" (during 0))
      (connected "m2" (always 1))
      (connected "m3" (outsideBrief 1))
      (up "m3" (duringBrief 0))
    ];
    at = let
      firing = [(fires {} "The exporter of ${server "m1"} cannot connect or log in to it.")];
    in {
      "14m" = [];
      "15m" = firing;
      "29m" = firing;
      "30m" = [];
    };
  };

  primaryMissing = scenario {
    alert = "IdrMongodbPrimaryMissing";
    input =
      member first primary outside
      ++ member first down during
      ++ others "m1" always
      # A stable primary, and an election.
      ++ member (on "m2" first) primary always
      ++ others "m2" always
      ++ member (on "m3" first) primary outsideBrief
      ++ member (on "m3" first) down duringBrief
      ++ others "m3" always
      # Without a status, nothing is known of the primary.
      ++ member (on "m4" first) primary ending
      ++ others "m4" ending;
    at = let
      firing = [(fires {} "${server "m1"} has seen no healthy primary in its replica set for 5 minutes. Without a primary, the set takes no writes.")];
    in {
      "14m" = [];
      "15m" = firing;
      "29m" = firing;
      "30m" = [];
    };
  };

  memberUnhealthy = let
    relabelled = on "m2" (promql.relabelled first);
  in
    scenario {
      alert = "IdrMongodbMemberUnhealthy";
      input =
        member first primary outside
        ++ member first down during
        ++ others "m1" always
        # Reachable, but in a state that serves nothing.
        ++ member fourth secondary outside
        ++ member fourth recovering during
        ++ member relabelled primary outside
        ++ member relabelled down during
        # A restart, and a new member that copies the data.
        ++ member (on "m3" first) primary outsideBrief
        ++ member (on "m3" first) down duringBrief
        ++ member (on "m3" fourth) copying always;
      at = let
        firing = map (labels:
          fires labels "${server (labels.machine or own.machine)} has seen the replica set member ${labels.exported_member_idx or labels.member_idx} down or in an unhealthy state for 10 minutes.")
        [first fourth relabelled];
      in {
        "19m" = [];
        "20m" = firing;
        "29m" = firing;
        "30m" = [];
      };
    };

  # The rules for members with and without a delay get the same input, of which
  # each reports only its own member.
  replicationLagging = let
    # Milliseconds, as the exporter reports them.
    time = minutes: toString (1798789266000 + minutes * 60000);
    advancing = from: "${time from}+60000x59";
    # Stands still after 9m and has caught up at 30m.
    interrupted = from: "${time from}+60000x9 ${time (from + 9)}x19 ${time (from + 30)}+60000x29";
    delayed = machine: seconds: {
      inherit machine;
      idr_mongodb_delay_seconds = toString seconds;
    };
    set = labels: {
      self ? second // {member_state = secondary.name;},
      primaryAt ? advancing 0,
      secondaryAt,
    }:
      member (labels // first) primary always
      ++ member (labels // second) secondary always
      ++ member (labels // third) arbiter always
      ++ [
        (sample "mongodb_members_optimeDate" (labels // first // {member_state = primary.name;}) primaryAt)
        (sample "mongodb_members_optimeDate" (labels // second // {member_state = secondary.name;}) secondaryAt)
        (sample "mongodb_members_self" (labels // self) (always 1))
      ];
    test = firing:
      scenario {
        alert = "IdrMongodbReplicationLagging";
        input =
          set {} {secondaryAt = interrupted 0;}
          # Always a minute behind, which is the limit.
          ++ set {machine = "m2";} {secondaryAt = advancing (-1);}
          # Idle for half an hour. The secondary has the next write a minute later.
          ++ set {machine = "m3";} {
            primaryAt = "${time 0}x29 ${time 30}x29";
            secondaryAt = "${time 0}x30 ${time 30}x28";
          }
          # The primary leaves the alert to the secondary.
          ++ set {machine = "m5";} {
            self = first // {member_state = primary.name;};
            secondaryAt = always (time 0);
          }
          # An hour behind on purpose, also with a minute more, and two hours.
          ++ set (delayed "m4" 3600) {secondaryAt = advancing (-60);}
          ++ set (delayed "m6" 3600) {secondaryAt = advancing (-61);}
          ++ set (delayed "m7" 7200) {secondaryAt = advancing (-120);}
          ++ set (delayed "m8" 3600) {secondaryAt = interrupted (-60);};
        at = {
          "20m" = [];
          "21m" = [(firing "12m 0s")];
          "29m" = [(firing "20m 0s")];
          "30m" = [];
        };
      };
  in {
    undelayed = test (duration: fires {} "The secondary ${server "m1"} is ${duration} behind the primary of its replica set. Its reads are stale, and it can need a new copy of the data if it falls behind the primary's oplog.");
    delayed = test (duration: fires (delayed "m8" 3600) "The delayed secondary ${server "m8"} is ${duration} further behind the primary of its replica set than its delay of 3600 seconds. It can need a new copy of the data if it falls behind the primary's oplog.");
  };
in {
  _class = "service";
  config.idr.telemetry.alerts =
    {
      idr-mongodb.tests = [unreachable];
      idr-mongodb-replica-set.tests = [primaryMissing memberUnhealthy replicationLagging.undelayed];
      # The group of a delayed member, which the service itself is not.
      idr-mongodb-delayed-3600 =
        (import ./alerts.nix {
          inherit lib unit;
          replicaSet = true;
          delay = 3600;
        }).alerts.idr-mongodb-delayed-3600
        // {tests = [replicationLagging.delayed];};
    }
    // lib.mapAttrs (_: _: {tests = import ../telemetry/checks/scheduled-backup.nix backup;})
    (import ../telemetry/scheduled-backup.nix backup);
}
