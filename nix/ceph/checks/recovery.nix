# All of a cluster's machines are off, and start again: the cluster forms
# from what its monitors and OSDs kept, with its data.
top: {lib, ...}: {
  perSystem = {
    pkgs,
    self',
    ...
  }: let
    common = import ./common.nix {inherit top lib self';};
    declaration = common.cluster {};
  in {
    checks.ceph-recovery = pkgs.testers.runNixOSTest {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "ceph-recovery";

      nodes =
        lib.mapAttrs (name: local: {
          imports = [(common.machine name)];
          system.services.ceph = common.service declaration local;
        })
        common.daemons;

      testScript =
        common.script
        + ''
          machines = [alpha, beta, gamma]

          form_cluster()
          alpha.wait_until_succeeds(admin + "fs ls --format json | jq -e '.[0].name == \"shared\"'", timeout=240)
          alpha.wait_until_succeeds("idr-ceph ceph rados --pool data put kept /etc/hostname", timeout=180)
          alpha.wait_until_succeeds(healthy, timeout=240)
          monitors = alpha.succeed(admin + "mon dump --format json | jq -c '[.mons[] | {name, addr: .public_addr}]'")

          with subtest("the cluster starts again after all of its machines were off"):
              for machine in machines:
                  machine.shutdown()
              form_cluster()
              alpha.wait_until_succeeds(healthy, timeout=240)
              alpha.succeed("idr-ceph ceph rados --pool data get kept - | grep alpha")
              alpha.succeed(admin + "fs ls --format json | jq -e '.[0].name == \"shared\"'")
              # The monitors are those of before, at their addresses, and
              # nothing was made anew.
              assert alpha.succeed(admin + "mon dump --format json | jq -c '[.mons[] | {name, addr: .public_addr}]'") == monitors
              alpha.succeed(admin + "osd dump --format json | jq -e '[.osds[] | select(.up == 1 and .in == 1)] | length == 3'")
              # No monitor's store and no OSD was made since the machines started.
              for machine in machines:
                  machine.fail("journalctl --boot --no-pager | grep -F -e 'Made the store of mon.' -e 'Made osd.'")
        '';
    };
  };
}
