# A cluster that a deployment forms on running machines, one after another:
# each switch succeeds, and every unit waits for the mesh, the other machines
# and its key without failing. Then what the managers keep by the clock, as
# declared: a directory's snapshot schedules with their retention, and the
# schedules that empty RBD's trash. A change to the declaration changes them,
# and those that leave it go.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    common = import ./common.nix {inherit top lib;};
    # Every kind of unit that waits for a new cluster.
    cluster = changes:
      lib.updateManyAttrsByPath [
        {
          path = ["idr" "ceph" "cluster" "auth"];
          update = auth: removeAttrs auth ["osd.1" "osd.2"];
        }
      ] (common.cluster (lib.recursiveUpdate {
          idr.ceph = {
            cluster.auth = {
              "mgr.c".key = common.key "mgr-c";
              "client.bootstrap-osd".key = common.key "osd-3";
              "client.crash".key = common.key "mirror-a";
            };
            clients.rgw-a = {
              entity = "client.rgw.a";
              meshId = "b2b2b2b2b2b2";
              psk = common.key "client-psk";
              key = common.key "rgw-a";
              caps = {
                mon = "allow rw";
                osd = "allow rwx";
              };
            };
          };
        }
        changes));
    declaration = cluster {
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
    changed = cluster {
      idr.ceph.cluster.fs.shared.snap_schedules = {
        "/" = {
          schedules = ["1h"];
          retention.h = 12;
        };
        "/reports".schedules = ["1w"];
      };
    };
    # The machines boot without the cluster and outside the mesh. A deployment
    # brings both, and so the machines' users in etcd.
    deployment = meshFixture: name: declared: {
      config,
      nodes,
      ...
    }: {
      idr.etcd.clusters = lib.mkIf (name == "alpha") {
        main.rbac = meshFixture.rbac (lib.mapAttrs (_: node: node.specialisation.declared.configuration) nodes);
      };
      system.services =
        {
          ceph = {
            imports = [top.self.modules.service.ceph declared];
            idr.ceph.daemons =
              {
                autoControl = true;
                autoMds = ["a"];
              }
              // (
                if name == "alpha"
                then {inherit (common.daemons.alpha) osd;}
                else {autoOsd.data.device = "/dev/vdb";}
              );
          };
        }
        // lib.optionalAttrs (name == "beta") {
          gateway = {
            imports = [top.self.modules.service.mesh top.self.modules.service.ceph-rgw config.system.services.ceph.idr.ceph.clients.rgw-a.module];
            idr.mesh.id = "b2b2b2b2b2b2";
            idr.ceph-rgw.client = "rgw-a";
          };
        };
    };
  in {
    checks.ceph-managers = pkgs.testers.runNixOSTest ({meshFixture, ...}: {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "ceph-managers";

      nodes =
        lib.mapAttrs (name: _: {config, ...}: {
          imports = [
            (common.machine name)
            {
              config = lib.mkIf (config.specialisation != {}) {
                idr.mesh.enable = lib.mkForce false;
                # alpha finds its own etcd through it.
                idr.etcd.proxy = lib.mkIf (name != "alpha") (lib.mkForce {});
                systemd.services.app.enable = lib.mkForce false;
              };
            }
          ];
          specialisation = {
            declared.configuration = deployment meshFixture name declaration;
            changed.configuration = deployment meshFixture name changed;
          };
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

          def unfailing():
              for machine in machines:
                  failed = machine.succeed("systemctl list-units --failed --plain --no-legend")
                  assert not failed, f"{machine.name}: {failed}"
                  shown = machine.succeed("systemctl show 'ceph*.service' 'gateway*.service' --property=Id,NRestarts")
                  units = [dict(line.split("=", 1) for line in block.splitlines()) for block in shown.strip().split("\n\n")]
                  assert "ceph-mon-auto.service" in [unit["Id"] for unit in units], units
                  restarted = [unit for unit in units if unit["NRestarts"] != "0"]
                  assert not restarted, f"{machine.name}: {restarted}"

          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")

          with subtest("machines that are deployed in turns wait for each other without failing"):
              for machine in machines:
                  machine.wait_for_unit("multi-user.target")
              # The first is deployed before etcd knows its user, which the
              # second brings, and the monitors have no quorum before the third.
              # Longer than a command waits for the monitors.
              for machine in [beta, alpha]:
                  switch("declared", [machine])
                  machine.sleep(25)
              switch("declared", [gamma])
              alpha.wait_until_succeeds(admin + "osd dump --format json | jq -e '[.osds[] | select(.up == 1)] | length == 3'", timeout=180)
              alpha.wait_until_succeeds(admin + "fs ls --format json | jq -e '.[0].name == \"shared\"'", timeout=120)
              beta.wait_until_succeeds("ip netns exec idr-mesh-gateway curl --silent --fail 'http://[::1]/'", timeout=120)
              alpha.wait_until_succeeds(healthy, timeout=180)
              unfailing()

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
              unfailing()

          with subtest("the managers record no module crashes"):
              alpha.succeed(admin + "crash ls --format json | jq -e 'map(select(.entity_name | startswith(\"mgr.\"))) == []'")
              alpha.succeed(admin + "health detail --format json | jq -e '.checks | has(\"RECENT_MGR_MODULE_CRASH\") | not'")
        '';
    });
  };
}
