# What the managers keep by the clock, as declared: a directory's snapshot
# schedules with their retention, and the schedules that empty RBD's trash.
# A change to the declaration changes them, and those that leave it go.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    common = import ./common.nix {inherit top lib;};
    declaration = common.cluster {
      idr.ceph.cluster = {
        fs.shared.snap_schedules."/" = {
          schedules = [
            "1h"
            {
              repeat = "1d";
              start = "2026-01-01T03:00:00";
            }
          ];
          retention = {
            h = 24;
            d = 7;
          };
        };
        # Ceph tells it as a day.
        rbd.rbd.trash_purge_schedules = ["24h"];
      };
    };
    changed = common.cluster {
      idr.ceph.cluster.fs.shared.snap_schedules = {
        "/" = {
          schedules = ["1h"];
          retention.h = 12;
        };
        "/reports".schedules = ["1w"];
      };
    };
  in {
    checks.ceph-managers = pkgs.testers.runNixOSTest {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "ceph-managers";

      nodes =
        lib.mapAttrs (name: local: {
          imports = [(common.machine name)];
          system.services.ceph = common.service declaration local;
          specialisation.changed.configuration.system.services.ceph = lib.mkForce (common.service changed local);
        })
        common.daemons;

      testScript =
        common.script
        + ''
          machines = [alpha, beta, gamma]
          snapshots = admin + "fs snap-schedule status {} --fs shared --format json"
          purges = admin + "rbd trash purge schedule list --format json"

          def settled():
              # The declaration is applied, and nothing is left to change.
              retry(lambda _: any(machine.execute("jq -e '.state.ok and .state.changed == 0' /run/idr-ceph-ceph-apply/status.json")[0] == 0 for machine in machines), timeout_seconds=180)

          form_cluster()
          alpha.wait_until_succeeds(admin + "fs ls --format json | jq -e '.[0].name == \"shared\"'", timeout=240)

          with subtest("the schedules are as declared"):
              alpha.wait_until_succeeds(snapshots.format("/") + " | jq -e 'map(.schedule) | sort == [\"1d\", \"1h\"]'", timeout=240)
              alpha.succeed(snapshots.format("/") + " | jq -e '.[] | select(.schedule == \"1d\") | .start == \"2026-01-01T03:00:00\"'")
              alpha.wait_until_succeeds(snapshots.format("/") + " | jq -e '.[0].retention == {\"h\": 24, \"d\": 7}'", timeout=60)
              alpha.wait_until_succeeds(purges + " | jq -e '[.[] | select(.name == \"rbd/\") | .schedule[].interval] == [\"1d\"]'", timeout=120)
              settled()


          with subtest("a change to the declaration changes the schedules"):
              switch("changed")
              alpha.wait_until_succeeds(snapshots.format("/") + " | jq -e 'map(.schedule) == [\"1h\"] and .[0].retention == {\"h\": 12}'", timeout=180)
              alpha.wait_until_succeeds(snapshots.format("/reports") + " | jq -e 'map(.schedule) == [\"1w\"]'", timeout=120)
              # The trash's schedule left the declaration.
              alpha.wait_until_succeeds(purges + " | jq -e '[.[] | .schedule[]] == []'", timeout=120)
              settled()

          with subtest("the managers record no module crashes"):
              alpha.succeed(admin + "crash ls --format json | jq -e 'map(select(.entity_name | startswith(\"mgr.\"))) == []'")
              alpha.succeed(admin + "health detail --format json | jq -e '.checks | has(\"RECENT_MGR_MODULE_CRASH\") | not'")
        '';
    };
  };
}
