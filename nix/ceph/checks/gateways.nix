# The cluster's gateways, each a mesh service of its own: a RADOS gateway
# serves S3 to a declared user, and an NFS server exports the filesystem. A
# user that leaves the configuration keeps its bucket and loses its access.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    common = import ./common.nix {inherit top lib;};
    gateway = "b2b2b2b2b2b2";
    nfs = "d4d4d4d4d4d4";
    consumer = "f6f6f6f6f6f6";
    accessKey = "AKIAIDRCEPHTEST00001";
    tenantKey = "AKIAIDRCEPHTEST00002";
    gateways = {
      idr.ceph = {
        secretSettings."client.rgw.a" = {
          # A value with each character that ceph.conf escapes.
          rgw_keystone_barbican_password.secret.exec = "printf %s 'pa#ss;w$r'\"'\"'d\"\\x'";
          rgw_keystone_admin_password_path.secretFile = common.key "s3-secret";
        };
        clients = {
          rgw-a = {
            entity = "client.rgw.a";
            meshId = gateway;
            psk = common.key "client-psk";
            key = common.key "rgw-a";
            caps = {
              mon = "allow rw";
              osd = "allow rwx";
            };
          };
          nfs-a = {
            meshId = nfs;
            psk = common.key "client-psk";
            key = common.key "nfs-a";
            caps = {
              mon = "allow r";
              osd = "allow rw tag cephfs data=shared";
              mds = "allow rw fsname=shared";
            };
          };
        };
      };
    };
    declaration = common.cluster (lib.recursiveUpdate gateways {
      idr.ceph.cluster.rgw.users."acme$bob" = {
        keys.${tenantKey} = common.key "s3-secret";
        user_quota.max_objects = 5;
        bucket_quota.max_size = "16M";
      };
      idr.ceph.cluster.rgw.users.reports = {
        display_name = "Reports";
        keys.${accessKey} = common.key "s3-secret";
      };
    });
    # The same without the gateway's user `reports`, with the bounds of the
    # tenant's quotas taken away, and with the gateway at another port.
    withoutUser = common.cluster (lib.recursiveUpdate gateways {
      idr.ceph.settings."client.rgw.a".rgw_frontends = "beast endpoint=[::]:8081";
      idr.ceph.cluster.rgw.users."acme$bob" = {
        keys.${tenantKey} = common.key "s3-secret";
        user_quota.max_objects = "unlimited";
        bucket_quota.max_size = "unlimited";
      };
    });
  in {
    checks.ceph-gateways = pkgs.testers.runNixOSTest {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "ceph-gateways";

      nodes = lib.mkMerge [
        (lib.mapAttrs (name: local: {
            imports = [(common.machine name)];
            system.services.ceph = common.service declaration local;
            specialisation.without-user.configuration.system.services.ceph = lib.mkForce (common.service withoutUser local);
          })
          common.daemons)
        {
          gamma = {
            config,
            pkgs,
            ...
          }: let
            clients = config.system.services.ceph.idr.ceph.clients;
          in {
            idr.privateGroups = [
              {
                name = "exports";
                owner = "NFS exports";
              }
              {
                name = "ganesha";
                user = "ganesha";
                owner = "NFS server";
              }
            ];
            users.users.ganesha = {
              isSystemUser = true;
              group = "ganesha";
            };
            # An existing installation can persist its root-owned recovery
            # directory as a mount point.
            systemd.mounts = [
              {
                where = "/var/lib/idr-ceph-nfs-files";
                what = "tmpfs";
                type = "tmpfs";
                wantedBy = ["local-fs.target"];
              }
            ];
            systemd.tmpfiles.rules = ["f /var/lib/idr-ceph-nfs-files/kept 0600 root root - original"];
            system.services.s3 = {config, ...}: {
              imports = [top.self.modules.service.mesh top.self.modules.service.ceph-rgw clients.rgw-a.module];
              idr.mesh.id = gateway;
              idr.mesh.rolling.enable = true;
              idr.mesh.peers.${consumer} = {
                psk = common.key "client-psk";
                inbound.rgw = {
                  proto = "tcp";
                  inherit (config.idr.ceph-rgw) port;
                };
              };
              idr.ceph-rgw.client = "rgw-a";
            };
            system.services.files = {
              imports = [top.self.modules.service.mesh top.self.modules.service.ceph-nfs clients.nfs-a.module common.manual];
              idr.mesh.id = nfs;
              idr.mesh.peers.${consumer} = {
                psk = common.key "client-psk";
                inbound.nfs = {
                  proto = "tcp";
                  port = 2049;
                };
              };
              idr.ceph-nfs = {
                user = "ganesha";
                group = "exports";
                client = "nfs-a";
                settings.EXPORT = [
                  {
                    Export_ID = 1;
                    Path = "/";
                    Pseudo = "/shared";
                    Access_Type = "RW";
                    Squash = "No_Root_Squash";
                    FSAL = {
                      Name = "CEPH";
                      Filesystem = "shared";
                      User_Id = "nfs-a";
                      Secret_Access_Key = lib.mkIf (config.specialisation == {}) (common.key "nfs-a");
                    };
                  }
                ];
              };
            };
          };
          # A service that uses S3 and NFS.
          alpha = {pkgs, ...}: {
            boot.supportedFilesystems = ["nfs"];
            environment.systemPackages = [
              pkgs.nfs-utils
              (pkgs.writeShellScriptBin "s3" ''
                secret=$(cat /run/secrets/s3-secret)
                exec nsenter --target "$(systemctl show shopper.service --property=MainPID --value)" --mount --net -- \
                  curl --noproxy '*' --silent --show-error --fail-with-body --max-time 20 \
                    --aws-sigv4 aws:amz:default:s3 --user "''${S3_ACCESS:-${accessKey}}:$secret" "''${@:2}" "http://${gateway}.mesh:''${S3_PORT:-80}$1"
              '')
            ];
            idr.secrets.s3-secret = common.key "s3-secret";
            system.services.shopper = {
              imports = [top.self.modules.service.mesh common.manual];
              idr.mesh.id = consumer;
              idr.mesh.peers.${gateway}.psk = common.key "client-psk";
              idr.mesh.peers.${nfs}.psk = common.key "client-psk";
              process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
              systemd.service.serviceConfig.DynamicUser = true;
            };
          };
        }
      ];

      testScript =
        common.script
        + ''
          with subtest("the gateway waits for the cluster outside the deployment"):
              start_all()
              alpha.wait_for_unit("idr-etcd-rbac-main.service")
              gamma.wait_for_unit("s3.service", timeout=60)
              gamma.wait_for_unit("multi-user.target", timeout=60)
              before = gamma.succeed("systemctl show s3 -P InvocationID")
              gamma.succeed("/run/current-system/bin/switch-to-configuration test", timeout=60)
              gamma.succeed("systemctl is-active s3.service", "jq -e '.ready == false' /run/idr-mesh-readiness/s3/status.json")
              assert gamma.succeed("systemctl show s3 -P InvocationID") == before
          # Any of them may apply the declaration, with the users' keys.
          for machine in [alpha, beta, gamma]:
              machine.succeed("systemd-run --unit=commands --setenv=PATH=$PATH sh -c 'while sleep 0.2; do grep -ahF radosgw-admin /proc/[0-9]*/cmdline; done > /run/commands'")
          form_cluster((gamma, "files"), (alpha, "shopper"))
          alpha.wait_until_succeeds(admin + "fs ls --format json | jq -e '.[0].name == \"shared\"'", timeout=120)
          started(gamma, "s3", 120)
          gamma.wait_until_succeeds("jq -e .ready /run/idr-mesh-readiness/s3/status.json", timeout=120)
          started(gamma, "files", 120)
          started(alpha, "shopper", 120)
          gateway = "idr-ceph ceph radosgw-admin "
          inside = 'nsenter --target "$(systemctl show shopper.service --property=MainPID --value)" --net -- '

          with subtest("the gateway's secret settings are in its ceph.conf, for its readers alone"):
              gamma.succeed("test $(stat -c %a /run/idr-ceph-s3-rgw-a/ceph.conf) = 640")
              gamma.succeed("test -s \"$(sed -n 's/^rgw_keystone_admin_password_path = //p' /run/idr-ceph-s3-rgw-a/ceph.conf)\"")
              told = gamma.succeed("ceph-conf -c /run/idr-ceph-s3-rgw-a/ceph.conf --name client.rgw.a --show-config-value rgw_keystone_barbican_password")
              assert told == "pa#ss;w$r'd\"\\x\n", told

          with subtest("a declared user reads and writes through the RADOS gateway"):
              alpha.wait_until_succeeds(gateway + "user info --uid reports | jq -e '.keys | length == 1 and .[0].access_key == \"${accessKey}\"'", timeout=240)
              alpha.wait_until_succeeds("s3 /orders -X PUT", timeout=120)
              alpha.succeed("s3 /orders/first -T /etc/hostname")
              alpha.succeed("s3 /orders/first | grep alpha")
              # No key reached a command's arguments.
              commands = "".join(machine.succeed("systemctl stop commands", "cat /run/commands") for machine in [alpha, beta, gamma])
              assert "metadata\0put\0user:reports" in commands
              assert alpha.succeed("cat /run/secrets/s3-secret").strip() not in commands

          with subtest("a user of a tenant has its keys and quotas"):
              alpha.wait_until_succeeds(gateway + "user info --uid 'acme$bob' | jq -e '(.tenant == \"acme\" or .user_id == \"acme$bob\") and (.keys | length == 1) and .user_quota.enabled and .user_quota.max_objects == 5 and .bucket_quota.enabled and .bucket_quota.max_size == 16777216'", timeout=180)
              alpha.succeed("S3_ACCESS=${tenantKey} s3 /crates -X PUT")
              alpha.succeed(gateway + "bucket stats --bucket acme/crates | jq -e '.owner == \"acme$bob\"'")

          with subtest("the NFS server exports the filesystem"):
              address = alpha.succeed('nsenter --target "$(systemctl show shopper.service --property=MainPID --value)" --mount --net -- getent ahostsv6 ${nfs}.mesh | head -n 1 | cut -d" " -f1').strip()
              alpha.succeed("mkdir -p /mnt/nfs")
              mount = inside + f"mount -t nfs4 -o vers=4.2,proto=tcp6 '[{address}]:/shared' /mnt/nfs"
              alpha.wait_until_succeeds(mount, timeout=180)
              pid = gamma.succeed("systemctl show -P MainPID files").strip()
              assert all(55000 <= int(i) <= 59999 for i in gamma.succeed(f"stat -c '%u %g' /proc/{pid}").split())
              assert gamma.succeed("systemctl show -P CapabilityBoundingSet files").strip() == "cap_sys_resource"
              gamma.succeed(
                  f"test $(stat -c %U:%G /proc/{pid}) = ganesha:exports",
                  f"grep -Eq '^CapEff:[[:space:]]+0+$' /proc/{pid}/status",
                  "mountpoint /var/lib/idr-ceph-nfs-files",
                  "grep -Fx original /var/lib/idr-ceph-nfs-files/kept",
                  "test $(stat -c %a /var/lib/idr-ceph-nfs-files) = 700",
                  "test $(stat -c %a /run/idr-ganesha-files) = 700",
                  "test $(stat -c %U:%G /var/lib/idr-ceph-nfs-files/kept) = ganesha:exports",
              )
              alpha.succeed("echo exported > /mnt/nfs/file && sync && grep exported /mnt/nfs/file")
              alpha.succeed("install -d -m 0770 -g 73003 /mnt/nfs/group")
              client = "setpriv --reuid=73001 --regid=73002"
              alpha.fail(client + " --clear-groups touch /mnt/nfs/group/denied")
              alpha.succeed(client + " --groups=73003 touch /mnt/nfs/group/allowed")
              assert alpha.succeed("stat -c %u:%g /mnt/nfs/group/allowed").strip() == "73001:73002"

          with subtest("the client reclaims its lock across an NFS server restart"):
              alpha.succeed("systemd-run --unit=holder flock -x /mnt/nfs/file ${lib.getExe' pkgs.coreutils "sleep"} infinity")
              alpha.wait_until_succeeds("lslocks -n | grep /mnt/nfs/file", timeout=15)
              gamma.succeed("systemctl restart files")
              assert gamma.succeed("systemctl show -P MainPID files").strip() != pid
              alpha.succeed("echo more >> /mnt/nfs/file && sync /mnt/nfs/file", timeout=90)
              alpha.fail("flock -n /mnt/nfs/file true")
              alpha.succeed("systemctl stop holder", "flock -n /mnt/nfs/file grep exported /mnt/nfs/file")
              alpha.succeed("umount /mnt/nfs")

          with subtest("a user that leaves the configuration keeps its bucket and loses its access"):
              before = gamma.succeed("systemctl show s3 -P InvocationID")
              switch("without-user")
              gamma.succeed("systemctl is-active s3.service")
              assert before != gamma.succeed("systemctl show s3 -P InvocationID")
              alpha.wait_until_succeeds(gateway + "user info --uid reports | jq -e '.suspended == 1 and (.keys | length == 0)'", timeout=180)
              # The gateway restarted with its new setting, and refuses the user.
              alpha.wait_until_succeeds("(S3_PORT=8081 s3 /orders/first >&2 && exit 1) || test $? -eq 22", timeout=120)
              alpha.succeed(gateway + "bucket stats --bucket orders | jq -e '.owner == \"reports\"'")
              alpha.succeed(gateway + "object stat --bucket orders --object first")

          with subtest("the NFS server now reads an export key from its private configuration"):
              conf = "/run/idr-ganesha-files/ganesha.conf"
              gamma.succeed(
                  f"test $(stat -c %a {conf}) = 600",
                  f"sed -n 's/^.*key = //p' /run/idr-secrets/svc-files--ceph-nfs-a | grep -Fqf - {conf}",
                  f"grep -Fzxq {conf} /proc/$(systemctl show -P MainPID files)/cmdline",
              )
              alpha.wait_until_succeeds(mount, timeout=120)
              alpha.succeed("grep exported /mnt/nfs/file", "umount /mnt/nfs")

          with subtest("a quota's bounds are taken away"):
              alpha.wait_until_succeeds(gateway + "user info --uid 'acme$bob' | jq -e '.user_quota.enabled and .user_quota.max_objects == -1 and .bucket_quota.enabled and .bucket_quota.max_size == -1'", timeout=180)
        '';
    };
  };
}
