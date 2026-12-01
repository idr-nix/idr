# Mirroring between two clusters: the main one on alpha, beta and gamma, and
# a second one on gamma alone. An RBD mirror of the second cluster takes an
# image of the first by its mirror snapshots, and a CephFS mirror of the
# first gives the snapshots of a directory to a filesystem of the second.
top: {lib, ...}: {
  perSystem = {
    pkgs,
    self',
    ...
  }: let
    common = import ./common.nix {inherit top lib self';};
    second = "d0d0d0d0d0d0";
    # A pool of the second cluster, which has one OSD.
    single = {
      size = 1;
      min_size = 1;
      pg_num = 8;
      pg_autoscale_mode = "off";
    };
    first = common.cluster {
      idr.ceph = {
        peers.site-b = {
          meshId = second;
          inherit (secondCluster.idr.ceph.settings.global) fsid;
          mons = ["x"];
          psk = common.key "client-psk";
          entity = "client.mirror-remote";
          key = common.key "client-other";
        };
        cluster = {
          auth."client.cephfs-mirror.a".key = common.key "nfs-a";
          rbd.rbd = {
            mirroring = {
              mode = "image";
              snapshot_schedules = ["1h"];
            };
            images.disk.mirroring = "snapshot";
          };
          fs.shared.mirroring = {
            peers.site-b = {
              client = "client.mirror-remote";
              fs = "backup";
            };
            directories = ["/projects"];
          };
        };
        # The second cluster's RBD mirror, which takes the images.
        clients.rbd-peer = {
          meshId = second;
          entity = "client.rbd-mirror-peer";
          psk = common.key "client-psk";
          key = common.key "tenant-one";
          caps = {
            mon = "profile rbd-mirror-peer";
            osd = "profile rbd";
          };
        };
      };
    };
    secondCluster = {
      idr.mesh.id = second;
      idr.ceph = {
        settings.global = {
          fsid = "7c2e1d3a-4b5f-4e6a-9d8c-1f2e3d4c5b6a";
          osd_memory_target = 939524096;
          mon_clock_drift_allowed = 30;
          # One OSD: pools of one copy, also those that the gateway makes
          # before the declaration is applied.
          osd_pool_default_size = 1;
          osd_pool_default_min_size = 1;
          osd_pool_default_pg_num = 8;
          mon_allow_pool_size_one = true;
        };
        mons = ["x"];
        psk = common.key "psk";
        keys.mon = common.key "mon";
        keys.admin = common.key "admin";
        peers.site-a = {
          inherit (common) meshId fsid;
          mons = ["a" "b" "c"];
          psk = common.key "client-psk";
          entity = "client.rbd-mirror-peer";
          key = common.key "tenant-one";
        };
        cluster = {
          auth = {
            "mgr.x".key = common.key "mgr-c";
            "mds.x".key = common.key "mds-b";
            "osd.0".key = common.key "osd-3";
            "client.rbd-mirror.x".key = common.key "mirror-a";
          };
          config.global = {
            mon_warn_on_pool_no_redundancy = false;
          };
          config.mon.mon_warn_on_insecure_global_id_reclaim_allowed = false;
          pools = {
            rbd = {
              application.rbd = {};
              properties = single;
            };
            backup_meta.properties = single;
            backup_data.properties = single;
          };
          fs.backup = {
            metadata_pool = "backup_meta";
            data_pools = ["backup_data"];
          };
          rbd.rbd.mirroring.peers.site-a = {
            client = "client.rbd-mirror-peer";
            direction = "rx-only";
          };
        };
        # The first cluster's managers and CephFS mirror, which give it
        # snapshots.
        clients.fs-peer = {
          meshId = common.meshId;
          entity = "client.mirror-remote";
          psk = common.key "client-psk";
          key = common.key "client-other";
          caps = {
            mon = "allow r";
            mds = "allow rwps fsname=backup";
            osd = "allow rw tag cephfs data=backup";
            mgr = "allow r";
          };
        };
      };
    };
    daemons = lib.recursiveUpdate common.daemons {alpha.cephfs-mirror.a = {};};
  in {
    checks.ceph-mirror = pkgs.testers.runNixOSTest {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "ceph-mirror";

      nodes = lib.mkMerge [
        (lib.mapAttrs (name: local: {
            imports = [(common.machine name)];
            # For the filesystems that the check mounts as the administrator.
            boot.kernelModules = ["fuse"];
            system.services.ceph = common.service first local;
          })
          daemons)
        {
          gamma = {
            # Two clusters' daemons.
            virtualisation.memorySize = lib.mkOverride 40 4096;
            system.services.ceph-b = {
              imports = [top.self.modules.service.ceph secondCluster common.manual];
              idr.ceph.daemons = {
                mon.x = {};
                mgr.x = {};
                mds.x = {};
                osd."0".device = "/dev/vdc";
                rbd-mirror.x = {};
              };
            };
          };
        }
      ];

      testScript =
        common.script
        + ''
          other = "timeout 30 idr-ceph ceph-b "
          rbd = "timeout 30 idr-ceph ceph rbd "
          # A filesystem as the administrator, mounted on the machine.
          def mount(machine, service, fs, target):
              machine.succeed(f"mkdir -p {target}")
              machine.succeed(f"idr-ceph {service} ceph-fuse {target} --client_fs {fs}")

          form_cluster((gamma, "ceph-b"))
          gamma.wait_until_succeeds(other + "ceph osd dump --format json | jq -e '[.osds[] | select(.up == 1)] | length == 1'", timeout=240)

          with subtest("an image of the first cluster is the second's too"):
              alpha.wait_until_succeeds(rbd + "info rbd/disk --format json | jq -e '.mirroring.mode == \"snapshot\" and .mirroring.primary'", timeout=240)
              alpha.wait_until_succeeds(admin + "rbd mirror snapshot schedule list --format json | jq -e '[.[] | select(.name == \"rbd/\") | .schedule[].interval] == [\"1h\"]'", timeout=120)
              gamma.wait_until_succeeds(other + "rbd mirror pool info rbd --format json | jq -e '.mode == \"image\" and .peers[0].site_name == \"site-a\" and .peers[0].direction == \"rx-only\"'", timeout=180)
              # Data that a mirror snapshot takes along.
              alpha.succeed("idr-ceph ceph rbd bench --io-type write --io-size 4K --io-total 1M rbd/disk")
              alpha.succeed("idr-ceph ceph rbd mirror image snapshot rbd/disk")
              gamma.wait_until_succeeds(other + "rbd mirror image status rbd/disk --format json | jq -e '.state | startswith(\"up+\")'", timeout=240)
              gamma.wait_until_succeeds(other + "rbd info rbd/disk --format json | jq -e '.mirroring.primary == false'", timeout=60)
              gamma.wait_until_succeeds(other + "rbd du rbd/disk --format json | jq -e '.images[0].used_size > 0'", timeout=180)

          with subtest("a directory's snapshots reach the second cluster"):
              mount(alpha, "ceph", "shared", "/mnt/first")
              alpha.succeed("mkdir -p /mnt/first/projects && echo mirrored > /mnt/first/projects/file && sync")
              alpha.succeed("mkdir /mnt/first/projects/.snap/taken")
              alpha.wait_until_succeeds(admin + "fs snapshot mirror peer_list shared --format json | jq -e '[.[] | .site_name] == [\"site-b\"]'", timeout=180)
              alpha.wait_until_succeeds(admin + "fs snapshot mirror ls shared --format json | jq -e '. == [\"/projects\"]'", timeout=60)
              mount(gamma, "ceph-b", "backup", "/mnt/second")
              gamma.wait_until_succeeds("grep mirrored /mnt/second/projects/.snap/taken/file", timeout=240)
        '';
    };
  };
}
