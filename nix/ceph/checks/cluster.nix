# A Ceph cluster of three machines on the mesh, from nothing: its monitors
# find each other, the declared state is applied, and a client service uses
# RADOS, an RBD image and CephFS.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    common = import ./common.nix {inherit top lib;};
    declaration = common.cluster {
      idr.ceph.cluster.rbd.rbd = {
        images.raw.snapshots.base = {};
        namespaces.replicas = {};
      };
    };
    # The cluster without its client, a pool, its filesystem and a monitor.
    reduced = let
      ceph = declaration.idr.ceph;
    in
      declaration
      // {
        idr =
          declaration.idr
          // {
            ceph =
              ceph
              // {
                mons = ["a" "b"];
                # A setting of every daemon, which then restarts.
                settings = ceph.settings // {global = ceph.settings.global // {osd_op_complaint_time = 31;};};
                clients = {};
                cluster =
                  ceph.cluster
                  // {
                    pools = removeAttrs ceph.cluster.pools ["data"];
                    fs = {};
                  };
              };
          };
      };
    reducedDaemons = common.daemons // {gamma = removeAttrs common.daemons.gamma ["mon"];};
  in {
    checks.ceph-cluster = pkgs.testers.runNixOSTest {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "ceph-cluster";

      nodes = lib.mkMerge [
        (lib.mapAttrs (name: local: {
            config,
            pkgs,
            ...
          }: {
            imports = [(common.machine name)];
            system.services.ceph = lib.mkIf (config.specialisation ? reduced) (common.service declaration local);
            system.services.replica = lib.mkIf (config.specialisation ? reduced) {
              imports = [config.system.services.ceph.idr.ceph.clients.app.module common.manual];
              idr.mesh.id = declaration.idr.ceph.clients.app.meshId;
              idr.ceph-client.app.rbd.maps."rbd/replicas/data" = {
                perInstanceSize = "128M";
                mount.path = "/mnt/replica";
              };
              process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
              systemd.service.serviceConfig.DynamicUser = true;
            };
            specialisation.reduced.configuration.system.services = {
              ceph = common.service reduced reducedDaemons.${name};
            };
          })
          common.daemons)
        {
          gamma = {
            config,
            pkgs,
            ...
          }: let
            store = config.system.services.store;
          in {
            # The 6.18 series, whose client takes the keys as of 6.18.66.
            boot.kernelPackages = pkgs.linuxPackages_6_18;

            # A service that uses the cluster as the client `app`.
            system.services.store = lib.mkIf (config.specialisation ? reduced) {
              imports = [config.system.services.ceph.idr.ceph.clients.app.module common.manual];
              idr.mesh.id = "a1a1a1a1a1a1";
              systemd.service.serviceConfig.ExecStartPost = let
                dir = store.idr.ceph-client.app.rbd.directory;
              in [
                "${pkgs.coreutils}/bin/dd if=/dev/zero of=${dir}/rbd/raw bs=512 count=1 conv=notrunc"
                "${pkgs.coreutils}/bin/dd if=${dir}/rbd/raw@base of=/dev/null bs=512 count=1"
                "${pkgs.coreutils}/bin/test ! -b ${dir}/rbd/disk"
              ];
              idr.ceph-client.app = {
                rbd.maps."rbd/disk".mount.path = "/mnt/disk";
                rbd.maps."rbd/raw" = {};
                rbd.maps."rbd/raw@base" = {};
                mounts."/mnt/shared" = {
                  fs = "shared";
                  quota = {
                    max_bytes = "1G";
                    max_files = 1000;
                  };
                };
              };
              process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
              systemd.service.serviceConfig.DynamicUser = true;
            };
            # Another service that maps a snapshot which `store` has.
            system.services.rival = lib.mkIf (config.specialisation ? reduced) {
              imports = [config.system.services.ceph.idr.ceph.clients.app.module common.manual];
              idr.mesh.id = "a1a1a1a1a1a1";
              idr.ceph-client.app.rbd.maps."rbd/raw@base" = {};
              process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
              systemd.service.serviceConfig.DynamicUser = true;
            };
            environment.systemPackages = lib.optionals (config.system.services ? store) [
              # The service's access to the cluster, in its network.
              (pkgs.writeShellScriptBin "as-store" ''
                exec nsenter --target "$(systemctl show store.service --property=MainPID --value)" --net -- \
                  "$1" -c ${store.idr.ceph-client.app.conf} --name client.app --keyring ${store.idr.ceph-client.app.keyring.path} "''${@:2}"
              '')
            ];
          };
        }
      ];

      testScript =
        common.script
        + ''
          import json
          from shlex import quote

          with subtest("the monitors form a quorum, and the OSDs join"):
              form_cluster((gamma, "store"), (alpha, "replica"), (beta, "replica"))

          with subtest("the declared state is applied"):
              alpha.wait_until_succeeds(admin + "fs ls --format json | jq -e '.[0].name == \"shared\"'", timeout=120)
              alpha.wait_until_succeeds(healthy, timeout=240)
              alpha.succeed(admin + "osd pool ls detail --format json | jq -e '[.[] | select(.pool_name == \"data\")][0] | .size == 2 and .pg_num == 8 and (.application_metadata | has(\"rados\"))'")
              # The cluster has the declared entities and no others.
              alpha.succeed(admin + "auth ls --format json | jq -e '[.auth_dump[].entity] | sort == [\"client.admin\", \"client.app\", \"mds.a\", \"mgr.a\", \"mgr.b\", \"osd.0\", \"osd.1\", \"osd.2\"]'")
              alpha.succeed(admin + "config dump --format json | jq -e '[.[] | select(.name == \"osd_pool_default_size\")][0].value == \"2\"'")

          with subtest("a client service uses RADOS, an RBD image and CephFS"):
              started(gamma, "store", 240)
              gamma.succeed("uname -r | grep -q '^6\\.18\\.'")
              # The first two bytes of a key tell its type: the kernel's
              # client takes this one, CEPH_CRYPTO_AES256KRB5.
              alpha.succeed(admin + "auth get-key client.app | base64 --decode | od --endian=little -An -tu2 -N2 | grep -E '^ +2$'")
              gamma.succeed("as-store rados --pool data put greeting /etc/hostname")
              gamma.succeed("as-store rados --pool data get greeting - | grep gamma")
              # Its capabilities name the pools that it uses.
              gamma.fail("as-store rados --pool fs_meta ls")
              gamma.succeed("echo image > /mnt/disk/file && echo filesystem > /mnt/shared/file && sync")
              gamma.succeed("findmnt --noheadings --output FSTYPE /mnt/disk | grep ext4")
              gamma.succeed("findmnt --noheadings --output FSTYPE /mnt/shared | grep ceph")
              # The mounted directory has its declared quota.
              gamma.succeed("getfattr --only-values --name ceph.quota.max_bytes /mnt/shared | grep -x 1073741824")
              gamma.succeed("getfattr --only-values --name ceph.quota.max_files /mnt/shared | grep -x 1000")
              # An image without a filesystem is a device that the service's group reads and writes, also after udev sets its owner and mode again.
              raw = gamma.succeed("readlink -f /run/idr-ceph-store-app-host/rbd/rbd/raw").strip()
              # A snapshot is mapped for reading only.
              gamma.succeed("test $(blockdev --getro /run/idr-ceph-store-app-host/rbd/rbd/raw@base) = 1")
              gamma.succeed("rbd device list --format json | jq -e 'map(select(.name == \"raw\" and .snap == \"base\")) | length == 1'")
              gamma.succeed(f"udevadm trigger --action=change --settle {raw}")
              gamma.succeed(f"getfacl --omit-header {raw} | grep -E '^group:.+:rw-'")

          with subtest("a restarted service finds its image and filesystem as they were"):
              gamma.succeed("systemctl restart idr-mesh-netns@store.service")
              started(gamma, "store", 120)
              gamma.wait_until_succeeds("grep image /mnt/disk/file && grep filesystem /mnt/shared/file", timeout=60)

          with subtest("a second service cannot take the first one's device"):
              gamma.succeed(
                  "systemctl start --no-block rival.service; "
                  "until journalctl -u rival-ceph-app-attach -o cat | grep -F 'rbd/raw@base is already mapped on this machine by the unit store-ceph-app-attach.service.'; do sleep 1; done; "
                  "systemctl stop idr-mesh-netns@rival.service; dd if=/run/idr-ceph-store-app-host/rbd/rbd/raw@base of=/dev/null bs=512 count=1 iflag=direct",
                  timeout=60,
              )

          with subtest("identical replicas create separate exclusive images"):
              identity = "/var/lib/idr-mesh-names/replica.json"
              volumes = {}
              for machine in (alpha, beta):
                  started(machine, "replica", 120)
                  owner = json.loads(machine.succeed(f"cat {identity}"))["state"]
                  volume = f"rbd/replicas/idr-${declaration.idr.ceph.clients.app.meshId}.{owner}.data"
                  volumes[machine.name] = volume
                  alpha.succeed(f"idr-ceph ceph rbd info {volume} --format json | jq -e '.size == 134217728'")
                  machine.succeed("mountpoint /mnt/replica", "hostname > /mnt/replica/owner && sync")
              assert volumes["alpha"] != volumes["beta"]
              gamma.fail("timeout 15 idr-ceph ceph rbd device map --options noudev,exclusive,mount_timeout=5 " + volumes["alpha"])
              gamma.succeed("dmesg | grep -F 'peer will not release lock'")

          with subtest("an instance detaches at shutdown and gets its own data back"):
              beta.shutdown()
              beta.start()
              beta.wait_for_unit("multi-user.target")
              beta.succeed("systemctl start --no-block ceph.service replica.service")
              started(beta, "replica", 90)
              beta.succeed("grep -x beta /mnt/replica/owner")
              alpha.wait_until_succeeds(healthy, timeout=90)

          with subtest("the name and reservations move the volume to a replacement VM"):
              alpha.succeed("systemctl stop idr-mesh-netns@replica.service")
              alpha.fail("findmnt /mnt/replica")
              # The namespace caches the identity when it starts, even on a standby.
              gamma.succeed("systemctl stop idr-mesh-netns@replica.service")
              for path in alpha.succeed(f"ls {identity}*").split():
                  contents = alpha.succeed(f"cat {path}")
                  gamma.succeed(f"umask 077; printf %s {quote(contents)} > {path}")
              alpha.succeed(f"mv {identity}* /root/")
              gamma.succeed("systemctl start --no-block replica.service")
              started(gamma, "replica", 60)
              gamma.succeed("grep -x alpha /mnt/replica/owner")
              beta.succeed("grep -x beta /mnt/replica/owner")

          with subtest("a different image under the same name is refused"):
              beta.succeed("systemctl stop idr-mesh-netns@replica.service")
              image = volumes["beta"]
              alpha.succeed(f"idr-ceph ceph rbd mv {image} {image}-kept",
                            f"idr-ceph ceph rbd create --size 128M {image}")
              beta.succeed("systemctl start --no-block replica.service")
              beta.wait_until_succeeds(f"journalctl -b -u replica-ceph-app-attach -o cat | grep -F '{image} has been replaced'", timeout=45)
              beta.fail("findmnt /mnt/replica")
              beta.succeed("systemctl stop idr-mesh-netns@replica.service")

          with subtest("what leaves the configuration keeps its data and loses its access"):
              # The service's machine first: its image and filesystem are
              # detached while the cluster still serves them.
              before = [alpha.succeed("cat /run/idr-ceph-ceph-mon.a/generation"), beta.succeed("cat /run/idr-ceph-ceph-mon.b/generation")]
              for machine in [gamma, alpha, beta]:
                  machine.succeed("/run/booted-system/specialisation/reduced/bin/switch-to-configuration test >&2", timeout=180)
              # The service is gone, with what the kernel held for it.
              gamma.fail("findmnt /mnt/shared || findmnt /mnt/disk || findmnt /mnt/replica")
              # Nothing on the machine waits for the cluster that it no longer reaches.
              gamma.succeed("timeout 60 sync")
              alpha.wait_until_succeeds(admin + "auth ls --format json | jq -e '[.auth_dump[].entity] | index(\"client.app\") | not'", timeout=120)
              alpha.wait_until_succeeds(admin + "mon dump --format json | jq -e '[.mons[].name] | sort == [\"a\", \"b\"]'", timeout=120)
              alpha.wait_until_succeeds(admin + "fs dump --format json | jq -e '.filesystems[0].mdsmap | .flags_state.refuse_client_session and .max_mds == 0'", timeout=120)
              # The pool and its object are there for the administrator.
              alpha.succeed("idr-ceph ceph rados --pool data get greeting - | grep gamma")
              alpha.succeed("idr-ceph ceph rbd info " + volumes["alpha"])
              alpha.succeed(admin + "fs ls --format json | jq -e '.[0].name == \"shared\"'")
              alpha.succeed(admin + "osd pool ls --format json | jq -e 'index(\"data\")'")

          with subtest("two monitors restart for a new setting, one after the other"):
              alpha.wait_until_succeeds(f"test -s /run/idr-ceph-ceph-mon.a/generation && test \"$(cat /run/idr-ceph-ceph-mon.a/generation)\" != '{before[0]}'", timeout=180)
              beta.wait_until_succeeds(f"test -s /run/idr-ceph-ceph-mon.b/generation && test \"$(cat /run/idr-ceph-ceph-mon.b/generation)\" != '{before[1]}'", timeout=180)
              alpha.wait_until_succeeds(admin + "quorum_status --format json | jq -e '.quorum_names | sort == [\"a\", \"b\"]'", timeout=120)
        '';
    };
  };
}
