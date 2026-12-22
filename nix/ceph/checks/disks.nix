# Disks and daemons: a daemon's crash report reaches the cluster; an OSD
# that is declared out is marked out, and stays out; an encrypted OSD's
# volume gets a new key in place of its old one; an OSD on a logical volume
# takes another one for its RocksDB, and the space that both are extended by.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    common = import ./common.nix {inherit top lib;};
    changes = {
      idr.ceph = {
        # A crashed daemon tells little of what it did before.
        settings.global.log_max_recent = 50;
        cluster.auth."client.crash".key = common.key "mirror-a";
      };
    };
    declaration = common.cluster changes;
    drained = common.cluster (lib.recursiveUpdate changes {idr.ceph.cluster.osds."2".out = true;});
    daemons = lib.recursiveUpdate common.daemons {
      beta.osd."1".device = "/dev/vg1/osd1";
      gamma.osd."2".encryption.key = common.key "luks";
    };
    drainedDaemons = lib.recursiveUpdate daemons {
      # A device for an OSD's RocksDB, which the OSD that exists did not have.
      beta.osd."1".db = "/dev/vg2/db1";
      gamma.osd."2".encryption = {
        key = common.key "psk";
        previousKey = common.key "luks";
      };
    };
  in {
    checks.ceph-disks = pkgs.testers.runNixOSTest {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "ceph-disks";

      nodes =
        lib.mapAttrs (name: local: {
          imports = [(common.machine name)];
          system.services.ceph = common.service declaration local;
          specialisation.drained.configuration.system.services.ceph = lib.mkForce (common.service drained drainedDaemons.${name});
        })
        daemons;

      testScript = {nodes, ...}: let
        keys = nodes.gamma.specialisation.drained.configuration.system.services.ceph.idr.secrets;
      in
        common.script
        + ''
          beta.succeed(
              "vgcreate vg1 /dev/vdb && lvcreate --yes --size 1500M --name osd1 vg1",
              "vgcreate vg2 /dev/vdc && lvcreate --yes --size 1G --name db1 vg2",
          )
          form_cluster()
          alpha.wait_until_succeeds(admin + "fs ls --format json | jq -e '.[0].name == \"shared\"'", timeout=240)
          alpha.wait_until_succeeds(healthy, timeout=240)
          alpha.succeed("idr-ceph ceph rados --pool data put kept /etc/hostname")

          with subtest("a daemon's crash report reaches the cluster"):
              beta.wait_for_unit("ceph-crash.service", timeout=60)
              crashed = beta.succeed("systemctl show ceph-osd-1.service --property=MainPID --value").strip()
              beta.succeed("touch /run/before-osd-crash")
              beta.succeed("systemctl kill --signal=SEGV --kill-whom=main ceph-osd-1.service")
              # A monitor's boot-time report may already be in the spool.
              crash_id = beta.wait_until_succeeds(
                  "find /var/lib/private/idr-ceph-ceph/crash -name done -newer /run/before-osd-crash "
                  """-execdir jq -er 'select(.entity_name == "osd.1") | .crash_id' meta ';' | grep .""",
                  timeout=60,
              ).strip()
              # It looks for reports when it starts, and every ten minutes,
              # with a key that the cluster must know by then.
              alpha.wait_until_succeeds(admin + "auth get client.crash", timeout=120)
              beta.succeed("systemctl restart ceph-crash.service")
              alpha.wait_until_succeeds(admin + f"crash info {crash_id} | jq -e '.entity_name == \"osd.1\"'", timeout=120)
              # The OSD runs again before the next deployment looks at its unit.
              beta.wait_until_succeeds(f"systemctl is-active ceph-osd-1.service && test \"$(systemctl show ceph-osd-1.service --property=MainPID --value)\" != {crashed}", timeout=120)
              alpha.wait_until_succeeds(admin + "osd dump --format json | jq -e '[.osds[] | select(.up == 1)] | length == 3'", timeout=120)

          with subtest("an OSD that is declared out is marked out, and stays out"):
              switch("drained")
              alpha.wait_until_succeeds(admin + "osd dump --format json | jq -e '[.osds[] | select(.osd == 2)][0] | .in == 0 and .up == 1'", timeout=120)
              alpha.succeed("sleep 15")
              alpha.succeed(admin + "osd dump --format json | jq -e '[.osds[] | select(.osd == 2)][0].in == 0'")
              # The cluster moves its data to the others, and serves it.
              alpha.wait_until_succeeds(admin + "osd safe-to-destroy 2", timeout=180)
              alpha.succeed("idr-ceph ceph rados --pool data get kept - | grep alpha")

          with subtest("a volume's new key replaces the old one"):
              gamma.wait_until_succeeds("journalctl --no-pager | grep -F 'Replaced the key of the volume of osd.2'", timeout=240)
              gamma.succeed("cryptsetup open --test-passphrase --key-file ${keys."luks-osd-2".path} /dev/vdb")
              gamma.fail("cryptsetup open --test-passphrase --key-file ${keys."luks-osd-2-previous".path} /dev/vdb")
              alpha.wait_until_succeeds(admin + "osd dump --format json | jq -e '[.osds[] | select(.up == 1)] | length == 3'", timeout=120)

          with subtest("an OSD that exists takes a device for its RocksDB"):
              beta.wait_until_succeeds("journalctl --no-pager | grep -F 'Attached /dev/vg2/db1 to osd.1'", timeout=240)
              alpha.wait_until_succeeds(admin + "osd metadata 1 --format json | jq -e '.bluefs_dedicated_db == \"1\"'", timeout=180)
              alpha.wait_until_succeeds(admin + "osd dump --format json | jq -e '[.osds[] | select(.up == 1)] | length == 3'", timeout=120)

          with subtest("an OSD that starts again takes the space that its volumes were extended by"):
              beta.succeed("lvextend --size 1900M vg1/osd1", "lvextend --size 1300M vg2/db1")
              beta.succeed("systemctl restart ceph-osd-1.service")
              alpha.wait_until_succeeds(
                  admin + f"osd metadata 1 --format json | jq -e '.bluestore_bdev_size == \"{1900 << 20}\" and .bluefs_db_size == \"{1300 << 20}\"'",
                  timeout=180,
              )
              beta.succeed("sleep 20")
              beta.succeed("systemctl is-active ceph-osd-1.service")
              beta.fail("journalctl --no-pager --since -30s | grep -F 'holds other data'")
              alpha.wait_until_succeeds(admin + "osd dump --format json | jq -e '[.osds[] | select(.up == 1)] | length == 3'", timeout=120)
              alpha.succeed("idr-ceph ceph rados --pool data get kept - | grep alpha")
        '';
    };
  };
}
