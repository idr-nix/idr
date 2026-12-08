# A pool follows a custom CRUSH rule using device classes. The cluster
# also creates an erasure code profile's rule and clones an image snapshot.
# A new declaration protects another snapshot and moves Ceph's own pool.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    common = import ./common.nix {inherit top lib;};
    layout = snapshots: {
      idr.ceph.cluster = {
        osds."0".device_class = "ssd";
        # Both class trees are there before a rule takes one.
        osds."1".device_class = "hdd";
        osds."2".device_class = "hdd";
        crush.rules = {
          # The first replica on the fast device, the others elsewhere.
          mixed.steps = ["take default class ssd" "chooseleaf firstn 1 type host" "emit" "take default class hdd" "chooseleaf firstn -1 type host" "emit"];
          coded.erasure_code_profile = "ec21";
          replicated-hdd = {
            root = "default";
            failure_domain = "host";
            device_class = "hdd";
          };
        };
        erasure_code_profiles.ec21 = {
          k = 2;
          m = 1;
          crush-failure-domain = "host";
        };
        pools.mixed = {
          application.rados = {};
          properties = common.smallPool // {crush_rule = "mixed";};
        };
        rbd.rbd.images = {
          golden = {
            size = "64M";
            inherit snapshots;
          };
          copy = {
            size = "64M";
            parent = {
              image = "golden";
              snapshot = "base";
            };
          };
        };
      };
    };
    declaration = common.cluster (layout {base = {};});
    changed = lib.recursiveUpdate (common.cluster (layout {
      base = {};
      kept.protected = true;
    })) {idr.ceph.cluster.existing_pool_properties.".mgr".crush_rule = "replicated-hdd";};
  in {
    checks.ceph-data = pkgs.testers.runNixOSTest {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "ceph-data";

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
          rbd = "timeout 30 idr-ceph ceph rbd "

          def settled():
              # The declaration is applied, and nothing is left to change.
              retry(lambda _: any(machine.execute("jq -e '.state.ok and .state.changed == 0' /run/idr-ceph-ceph-apply/status.json")[0] == 0 for machine in machines), timeout_seconds=180)

          form_cluster()
          alpha.wait_until_succeeds(admin + "fs ls --format json | jq -e '.[0].name == \"shared\"'", timeout=240)

          with subtest("a pool follows a rule of its own steps"):
              alpha.wait_until_succeeds(admin + "osd tree --format json | jq -e '[.nodes[] | select(.name == \"osd.0\")][0].device_class == \"ssd\"'", timeout=240)
              alpha.wait_until_succeeds(admin + "osd crush rule dump mixed --format json | jq -e '[.steps[] | select(.op == \"take\") | .item_name] == [\"default~ssd\", \"default~hdd\"]'", timeout=180)
              alpha.wait_until_succeeds(admin + "osd pool get mixed crush_rule --format json | jq -e '.crush_rule == \"mixed\"'", timeout=180)
              # The fast device has the first replica of whatever the pool holds.
              for name in ["one", "two", "three", "four"]:
                  alpha.succeed(admin + f"osd map mixed {name} --format json | jq -e '.up[0] == 0 and (.up | length) == 2'")
              alpha.succeed(admin + "osd crush rule dump coded --format json | jq -e '.type == 3'")

          with subtest("an image is a clone of a declared snapshot"):
              alpha.wait_until_succeeds(rbd + "info rbd/copy --format json | jq -e '.parent.image == \"golden\" and .parent.snapshot == \"base\"'", timeout=180)
              alpha.succeed(rbd + "snap ls rbd/golden --format json | jq -e 'map(.name) == [\"base\"]'")

          with subtest("what is as declared is left"):
              settled()
              alpha.wait_until_succeeds(healthy, timeout=120)


          with subtest("a change to the declaration is applied"):
              switch("changed")
              alpha.wait_until_succeeds(rbd + "snap ls rbd/golden --format json | jq -e '[.[] | select(.name == \"kept\")][0].protected == \"true\"'", timeout=120)
              settled()

          with subtest("the pool that Ceph made itself takes its declared rule, and keeps it"):
              mgr_rule = admin + "osd pool get .mgr crush_rule --format json | jq -e '.crush_rule == \"replicated-hdd\"'"
              alpha.succeed(mgr_rule)
              alpha.succeed(admin + "osd pool set .mgr crush_rule replicated_rule")
              alpha.wait_until_succeeds(mgr_rule, timeout=120)
              settled()
        '';
    };
  };
}
