# A cluster on one machine that keeps one copy of everything, for S3: two
# slow OSDs hold the objects, and a fast one the gateway's indexes. A changed
# setting restarts the OSDs, although Ceph never says that it can do without
# one.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    common = import ./common.nix {inherit top lib;};
    gateway = "b2b2b2b2b2b2";
    consumer = "f6f6f6f6f6f6";
    accessKey = "AKIAIDRCEPHTEST00001";
    replacement = "AKIAIDRCEPHTEST00002";
    single = rule: {
      application.rgw = {};
      properties = {
        size = 1;
        min_size = 1;
        pg_num = 8;
        pg_autoscale_mode = "off";
        crush_rule = rule;
      };
    };
    declaration = changes:
      common.gatewayCluster (lib.recursiveUpdate {
          idr.ceph = {
            mons = ["a"];
            settings.global = {
              osd_pool_default_size = 1;
              osd_pool_default_min_size = 1;
              osd_pool_default_pg_num = 8;
              mon_allow_pool_size_one = true;
            };
            cluster = {
              config.global = {
                osd_pool_default_size = 1;
                mon_warn_on_pool_no_redundancy = false;
              };
              osds."0".device_class = "hdd";
              osds."1".device_class = "hdd";
              osds."2".device_class = "nvme";
              crush.rules.slow = {
                failure_domain = "osd";
                device_class = "hdd";
              };
              crush.rules.fast = {
                failure_domain = "osd";
                device_class = "nvme";
              };
              pools = {
                "s3.data" = single "slow";
                "s3.index" = single "fast";
                "s3.non-ec" = single "fast";
              };
              existing_pool_properties = lib.genAttrs [".mgr" ".rgw.root" "main-a.rgw.control" "main-a.rgw.log" "main-a.rgw.meta"] (_: {crush_rule = "fast";});
              rgw = {
                realm = "storage";
                zonegroup.name = "main";
                zone = {
                  name = "main-a";
                  settings.placement_pools = [
                    {
                      key = "default-placement";
                      val = {
                        index_pool = "s3.index";
                        data_extra_pool = "s3.non-ec";
                        storage_classes.STANDARD.data_pool = "s3.data";
                      };
                    }
                  ];
                };
                endpoint = "http://${gateway}.mesh";
                users.reports.keys.${replacement} = common.key "client-other";
                buckets.orders.owner = "reports";
              };
            };
            clients.rgw-a = {
              entity = "client.rgw.a";
              meshId = gateway;
              psk = common.key "client-psk";
              key = common.key "rgw-a";
              caps = {
                mon = "allow rw";
                osd = "allow rwx";
              };
            };
          };
        }
        changes);
    local = {
      mon.a = {};
      mgr.a = {};
      osd = {
        "0".device = "/dev/vdb";
        "1".device = "/dev/vdc";
        "2".device = "/dev/vdd";
      };
    };
  in {
    checks.ceph-single = pkgs.testers.runNixOSTest {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "ceph-single";

      nodes.alpha = {config, ...}: {
        imports = [(common.machine "alpha")];
        virtualisation = {
          memorySize = lib.mkOverride 40 5120;
          emptyDiskImages = lib.mkForce [2048 2048 2048];
        };
        # Both keys work until the application has switched.
        system.services.ceph = common.service (declaration {idr.ceph.cluster.rgw.users.reports.keys.${accessKey} = common.key "s3-secret";}) local;
        system.services.s3 = {
          imports = [top.self.modules.service.ceph-rgw config.system.services.ceph.idr.ceph.clients.rgw-a.module common.manual];
          idr.mesh.id = gateway;
          idr.ceph-rgw.clients.orders = {
            meshId = consumer;
            psk = common.key "client-psk";
            bucket = "orders";
            user = "reports";
            accessKey =
              if config.specialisation == {}
              then replacement
              else accessKey;
          };
          idr.ceph-rgw.client = "rgw-a";
        };
        specialisation.changed.configuration.system.services.ceph =
          lib.mkForce (common.service (declaration {idr.ceph.settings.osd.osd_op_history_size = 30;}) local);
      };

      # A service that uses S3.
      nodes.beta = {nodes, ...}: let
        shopper = host: {config, ...}: let
          s3 = config.idr.ceph-rgw-client.orders;
        in {
          imports = [top.self.modules.service.mesh common.manual host.system.services.s3.idr.ceph-rgw.clients.orders.module];
          process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
          systemd.service.serviceConfig = {
            DynamicUser = true;
            RuntimeDirectory = "shopper";
            ExecReload = config.systemd.lib.escapeSystemdExecArgs [
              (lib.getExe pkgs.curl)
              "--noproxy"
              "*"
              "--silent"
              "--show-error"
              "--fail"
              "--max-time"
              "20"
              "--aws-sigv4"
              "aws:amz:default:s3"
              "--variable"
              "key@${s3.secretKey.path}"
              "--expand-user"
              "${s3.accessKey}:{{key:trim}}"
              "--output"
              "/run/shopper/body"
              "${s3.endpoint}/${s3.bucket}/first"
            ];
          };
        };
      in {
        system.services.shopper = shopper nodes.alpha;
        specialisation.changed.configuration.system.services.shopper = lib.mkForce (shopper nodes.alpha.specialisation.changed.configuration);
      };

      testScript = {nodes, ...}: let
        key = nodes.beta.system.services.shopper.idr.ceph-rgw-client.orders.secretKey.path;
      in
        common.tools
        + ''
          import json

          gateway = "idr-ceph ceph radosgw-admin "
          rados = "timeout 30 idr-ceph ceph rados "

          def settled():
              # The declaration is applied, and nothing is left to change.
              alpha.wait_until_succeeds("jq -e '.state.ok and .state.changed == 0' /run/idr-ceph-ceph-apply/status.json", timeout=300)

          def invocations():
              return alpha.succeed("systemctl show --property=InvocationID --value ceph-osd-0 ceph-osd-1 ceph-osd-2").split()

          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          alpha.succeed("systemctl start --no-block ceph.service s3.service")
          beta.succeed("systemctl start --no-block shopper.service")
          alpha.wait_until_succeeds(admin + "osd dump --format json | jq -e '[.osds[] | select(.up == 1)] | length == 3'", timeout=600)
          started(alpha, "s3", 600)
          started(beta, "shopper")

          beta.succeed("install -m 0400 ${key} /run/first-key")
          first = (
              "nsenter --target $(systemctl show shopper.service --property=MainPID --value) --mount --net -- "
              "curl --noproxy '*' --silent --show-error --max-time 20 --aws-sigv4 aws:amz:default:s3 "
              "--variable key@/run/first-key --expand-user '${accessKey}:{{key:trim}}' http://${gateway}.mesh/orders/first"
          )
          fetch = "systemctl reload shopper && grep -x beta /run/shopper/body"

          with subtest("objects are on the slow devices, and their index is on the fast one"):
              beta.wait_until_succeeds(first + " --fail -T /etc/hostname", timeout=600)
              beta.succeed(fetch)
              settled()
              alpha.succeed(f"{rados} --pool s3.data ls | grep _first$")
              marker = alpha.succeed(gateway + "bucket stats --bucket orders | jq -r .id").strip()
              alpha.succeed(f"{rados} --pool s3.index ls | grep -F .dir.{marker}")
              devices = json.loads(alpha.succeed(admin + "pg ls --format json"))["pg_stats"]
              names = {pool["pool"]: pool["pool_name"] for pool in json.loads(alpha.succeed(admin + "osd dump --format json"))["pools"]}
              placed = {(names[int(group["pgid"].split(".")[0])].endswith(".data"), *group["acting"]) for group in devices}
              assert placed == {(True, 0), (True, 1), (False, 2)}, placed
              alpha.wait_until_succeeds(healthy, timeout=120)

          with subtest("placement groups serve on the OSD that they moved to"):
              epoch = admin + "osd dump --format json | jq .epoch"

              def quiet():
                  # The manager resizes pools in steps, each with a new map.
                  alpha.wait_until_succeeds(f"before=$({epoch}); sleep 8; test $({epoch}) = $before", timeout=180)

              # osd.0 hands over its groups late, on the newest map: osd.2 has
              # announced itself for those of osd.1, and no other map follows.
              alpha.succeed(admin + "osd pool set noautoscale", admin + "osd pool create moving 8 8 replicated slow")
              alpha.wait_until_succeeds(admin + "pg ls-by-pool moving --format json | jq -e '.pg_stats | (map(.acting[0]) | unique) == [0, 1] and all(.state == \"active+clean\")'", timeout=60)
              # Its next beacon says that it has looked at removed snapshots since
              # it started, and that makes a map as well.
              alpha.succeed(admin + "osd set nodown", admin + "tell osd.0 config set osd_beacon_report_interval 1")
              quiet()
              # Without a connection to the monitor, osd.0 gets the maps
              # together afterwards, and not one by one.
              alpha.succeed("systemctl kill --signal=STOP ceph-osd-0", "systemctl restart ceph-mon-a")
              alpha.wait_until_succeeds(admin + "osd pool set moving crush_rule fast", timeout=60)
              alpha.wait_until_succeeds(admin + "osd dump --format json | jq -e '(.pools[] | select(.pool_name == \"moving\").last_change | tonumber) as $moved | .osds[] | select(.osd == 2).up_thru >= $moved'", timeout=60)
              quiet()
              alpha.succeed("systemctl kill --signal=CONT ceph-osd-0")
              alpha.succeed("timeout 20 idr-ceph ceph rados --pool moving ls", admin + "osd unset nodown")

          with subtest("the application reads the object with its new key before the old one retires"):
              beta.succeed("/run/booted-system/specialisation/changed/bin/switch-to-configuration test")
              beta.succeed("test -s ${key}")
              beta.fail("cmp -s /run/first-key ${key}")
              beta.wait_until_succeeds(fetch, timeout=60)

          with subtest("a changed setting restarts every OSD, and their only copies are served again"):
              alpha.fail(admin + "osd ok-to-stop 0")
              before = invocations()
              alpha.succeed("/run/booted-system/specialisation/changed/bin/switch-to-configuration test")
              retry(lambda _: all(now != then for now, then in zip(invocations(), before)), timeout_seconds=240)
              for osd in range(3):
                  alpha.wait_until_succeeds(f"idr-ceph ceph ceph config show osd.{osd} osd_op_history_size | grep -x 30", timeout=60)
              beta.wait_until_succeeds(first + " -o /dev/null -w '%{http_code}' | grep -x 403", timeout=120)
              beta.wait_until_succeeds(fetch, timeout=60)
        '';
    };
  };
}
