# Two zones of one realm in two clusters: the main cluster on alpha, beta and
# gamma has the master zone, and a second cluster on gamma joins the zone
# group with a zone of its own. Users and objects that the master zone has
# reach the other zone through the gateways' sync.
top: {lib, ...}: {
  perSystem = {
    pkgs,
    self',
    ...
  }: let
    common = import ./common.nix {inherit top lib self';};
    second = "d0d0d0d0d0d0";
    # The gateways of the master zone and of the other zone.
    master = "b2b2b2b2b2b2";
    other = "e5e5e5e5e5e5";
    accessKey = "AKIAIDRCEPHTEST00001";
    systemKey = "AKIAIDRCEPHSYNC00001";
    system_key = {
      access_key = systemKey;
      secret_key = common.key "s3-secret";
    };
    # The gateways look for changes to sync more often than by default.
    sync = {
      rgw_meta_sync_poll_interval = 5;
      rgw_data_sync_poll_interval = 5;
    };
    gatewayCaps = {
      mon = "allow rw";
      osd = "allow rwx";
    };
    first = common.cluster {
      idr.ceph = {
        settings.client = sync;
        clients.rgw-a = {
          entity = "client.rgw.a";
          meshId = master;
          psk = common.key "client-psk";
          key = common.key "rgw-a";
          caps = gatewayCaps;
        };
        cluster.rgw = {
          realm = "storage";
          zonegroup.name = "main";
          zone = {
            name = "main-a";
            endpoints = ["http://${master}.mesh"];
            inherit system_key;
          };
          users = {
            sync = {
              display_name = "Synchronization";
              system = true;
              keys.${systemKey} = common.key "s3-secret";
            };
            reports = {
              display_name = "Reports";
              keys.${accessKey} = common.key "s3-secret";
            };
          };
        };
      };
    };
    single = {
      size = 1;
      min_size = 1;
    };
    secondCluster = {
      idr.mesh.id = second;
      # The second cluster reaches the master zone's gateway.
      idr.mesh.peers.${master}.psk = common.key "client-psk";
      idr.ceph = {
        settings.client = sync;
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
        cluster = {
          auth = {
            "mgr.x".key = common.key "mgr-c";
            "osd.0".key = common.key "osd-3";
          };
          config.global = {
            mon_warn_on_pool_no_redundancy = false;
          };
          config.mon.mon_warn_on_insecure_global_id_reclaim_allowed = false;
          pools.data = {
            application.rados = {};
            properties = single;
          };
          rgw = {
            realm = "storage";
            zonegroup.name = "main";
            zone = {
              name = "main-b";
              endpoints = ["http://${other}.mesh"];
              inherit system_key;
            };
            master = "http://${master}.mesh";
          };
        };
        clients.rgw-b = {
          entity = "client.rgw.b";
          meshId = other;
          psk = common.key "client-psk";
          key = common.key "nfs-a";
          caps = gatewayCaps;
        };
      };
    };
    # A gateway, whose zone's other gateway and the other cluster reach it.
    gateway = id: peers: client: module: {
      imports = [top.self.modules.service.mesh top.self.modules.service.ceph-rgw module common.manual];
      idr.mesh.id = id;
      idr.mesh.peers = lib.genAttrs peers (_: {
        psk = common.key "client-psk";
        inbound = [
          {
            proto = "tcp";
            port = 80;
          }
        ];
      });
      idr.ceph-rgw.client = client;
    };
  in {
    checks.ceph-multisite = pkgs.testers.runNixOSTest {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "ceph-multisite";

      nodes = lib.mkMerge [
        (lib.mapAttrs (name: local: {
            imports = [(common.machine name)];
            system.services.ceph = common.service first local;
          })
          common.daemons)
        {
          alpha = {config, ...}: {
            idr.secrets-source.s3-secret = common.key "s3-secret";
            system.services.s3a = gateway master [other second] "rgw-a" config.system.services.ceph.idr.ceph.clients.rgw-a.module;
          };
          gamma = {config, ...}: {
            # Two clusters' daemons, and a gateway.
            virtualisation.memorySize = lib.mkOverride 40 4096;
            idr.secrets-source.s3-secret = common.key "s3-secret";
            system.services.ceph-b = {
              imports = [top.self.modules.service.ceph secondCluster common.manual];
              idr.ceph.daemons = {
                mon.x = {};
                mgr.x = {};
                osd."0".device = "/dev/vdc";
              };
            };
            system.services.s3b = gateway other [master] "rgw-b" config.system.services.ceph-b.idr.ceph.clients.rgw-b.module;
          };
        }
      ];

      testScript =
        common.script
        + ''
          gateway = "idr-ceph ceph radosgw-admin "
          other = "idr-ceph ceph-b radosgw-admin "

          # S3 as the user, to a gateway on its own machine.
          def s3(machine, service, path, *arguments):
              return (
                  f"secret=$(cat /run/secrets/s3-secret) && nsenter --net=/run/idr-mesh-netns/{service}/namespace "
                  + "curl --noproxy '*' --silent --show-error --fail-with-body --max-time 60 "
                  + f"--aws-sigv4 aws:amz:default:s3 --user ${accessKey}:$secret {' '.join(arguments)} http://[::1]{path}"
              )

          form_cluster((gamma, "ceph-b"), (alpha, "s3a"), (gamma, "s3b"))

          with subtest("the second cluster's zone joins the realm"):
              alpha.wait_until_succeeds(gateway + "period get | jq -e '[.period_map.zonegroups[0].zones[].name] | sort == [\"main-a\", \"main-b\"]'", timeout=300)
              gamma.wait_until_succeeds(other + "period get | jq -e '.master_zone != \"\" and ([.period_map.zonegroups[0].zones[].name] | sort == [\"main-a\", \"main-b\"])'", timeout=120)
              gamma.succeed(other + "zone get --rgw-zone main-b | jq -e '.system_key.access_key == \"${systemKey}\"'")

          with subtest("users and objects of the master zone reach the other zone"):
              started(alpha, "s3a", 180)
              started(gamma, "s3b", 180)
              gamma.wait_until_succeeds(other + "user info --uid reports | jq -e '.keys[0].access_key == \"${accessKey}\"'", timeout=240)
              alpha.wait_until_succeeds(s3(alpha, "s3a", "/orders", "-X PUT"), timeout=120)
              alpha.succeed(s3(alpha, "s3a", "/orders/first", "-T /etc/hostname"))
              gamma.wait_until_succeeds(s3(gamma, "s3b", "/orders/first") + " | grep alpha", timeout=240)
        '';
    };
  };
}
