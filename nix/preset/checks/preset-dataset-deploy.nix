top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.preset-dataset-deploy = pkgs.testers.runNixOSTest {
      imports = [top.self.modules.nixosTest.disk-storage];
      name = "preset-dataset-deploy";
      node.pkgsReadOnly = false;
      globalTimeout = 15 * 60;

      nodes.machine = {
        config,
        pkgs,
        ...
      }: let
        example = top.self.nixosConfigurations."example-${pkgs.stdenv.hostPlatform.system}".config;
      in {
        imports = builtins.attrValues top.self.modules.nixos;
        _module.args.inputs = top.inputs;
        virtualisation = {
          memorySize = 2048;
          cores = 2;
          emptyDiskImages = [512];
        };
        networking.useDHCP = false;
        idr.preset.base = {
          id = "24a1c017a17e";
          inherit (top) inputs;
        };
        services.openssh.enable = false;
        boot.initrd.network.ssh.enable = false;
        virtualisation.podman.enable = false;
        boot.supportedFilesystems = ["zfs"];
        boot.zfs.devNodes = lib.mkForce "/dev";
        boot.zfs.extraPools = ["p1"];
        disko.devices.zpool.p1 = {
          type = "zpool";
          rootFsOptions = {
            mountpoint = "/p1";
            canmount = "off";
          };
          datasets.workload.type = "zfs_fs";
        };
        system.services.workload = {
          idr.dataDirs.default.path = "/p1/workload";
          idr.dataDirs.default.requiredMount = true;
          idr.stateDirectories.default = "/var/lib/private/workload";
          process.argv = [
            pkgs.runtimeShell
            "-c"
            "printf deployed > \"$STATE_DIRECTORY/deployed\""
          ];
          systemd.service.serviceConfig = {
            Type = "oneshot";
            Restart = "no";
            RemainAfterExit = true;
            DynamicUser = true;
            StateDirectory = "workload";
          };
        };
        environment.persistence."/persist".directories = ["/var/lib/nixos"];
        systemd.services.initialize-test-pool = {
          requiredBy = ["disko-zfs.service"];
          before = ["disko-zfs.service" "zfs-import-p1.service"];
          after = ["dev-vdb.device" "systemd-modules-load.service"];
          requires = ["dev-vdb.device"];
          unitConfig.DefaultDependencies = false;
          path = [config.boot.zfs.package];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            if ! zpool list p1; then
              zpool import -N -d /dev p1 || zpool create -f -O mountpoint=/p1 -O canmount=off p1 /dev/vdb
            fi
          '';
        };

        specialisation.updated.configuration = {
          users.users.my-app = {
            isSystemUser = true;
            group = "my-app";
          };
          users.groups.my-app = {};
          disko.devices.zpool.p1.rootFsOptions = {
            inherit (example.disko.devices.zpool.p1.rootFsOptions) acltype xattr dnodesize;
          };
          disko.devices.zpool.p1.datasets.my-app = {
            type = "zfs_fs";
            options = {
              mountpoint = "legacy";
              compression = "lz4";
            };
            mountpoint = "/p1/my-app";
          };
          # The test VM runner replaces fileSystems with this option.
          virtualisation.fileSystems."/p1/my-app" = {
            device = "p1/my-app";
            fsType = "zfs";
          };
          disko.devices.zpool.p1.datasets.moved = {
            type = "zfs_fs";
            options.mountpoint = "/p1/moved-data";
          };
          system.services.workload.idr.dataDirs.default = {
            path = lib.mkForce "/p1/moved-data/app";
            requiredMount = lib.mkForce "/p1/moved-data";
          };
          environment.persistence."/persist".directories = [
            {
              directory = "/var/lib/my-app";
              user = "my-app";
              group = "my-app";
              mode = "0700";
            }
          ];
          systemd.tmpfiles.rules = ["d /p1/my-app 0700 my-app my-app -"];
          systemd.services.my-app = {
            wantedBy = ["multi-user.target"];
            unitConfig.RequiresMountsFor = ["/p1/my-app" "/var/lib/my-app"];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              User = "my-app";
              Group = "my-app";
            };
            script = "test -w /p1/my-app && test -w /var/lib/my-app";
          };
        };
      };

      testScript = ''
        start_all()
        machine.wait_for_unit("multi-user.target")

        with subtest("ZFS mounts the inherited data directory on reboot"):
            machine.wait_for_unit("workload.service")
            assert machine.succeed("cat /p1/workload/data/deployed") == "deployed"
            machine.succeed("rm /p1/workload/data/deployed")
            machine.shutdown()
            machine.start()
            machine.wait_for_unit("multi-user.target")
            machine.wait_for_unit("workload.service")
            machine.fail("findmnt --fstab --mountpoint /p1/workload")
            assert machine.succeed("findmnt -n -o SOURCE --mountpoint /p1/workload").strip() == "p1/workload"
            assert machine.succeed("cat /p1/workload/data/deployed") == "deployed"

        machine.fail("zfs list p1/my-app")
        machine.fail("zfs list p1/moved")
        machine.succeed("zfs create -o mountpoint=none p1/keep-me")

        with subtest("activate a new dataset declaration on a running server"):
            try:
                machine.succeed(
                    "/run/current-system/specialisation/updated/bin/switch-to-configuration test",
                    timeout=180,
                )
            except Exception:
                print(machine.execute("stat -c '%U %G %a %n' /p1/my-app /var/lib/my-app /persist/var/lib/my-app"))
                print(machine.execute("systemctl --failed --no-pager"))
                raise
            machine.wait_for_unit("multi-user.target")
            machine.wait_for_unit("my-app.service")
            assert machine.succeed("findmnt -n -o SOURCE /p1/my-app").strip() == "p1/my-app"
            assert machine.succeed("zfs get -H -o value compression p1/my-app").strip() == "lz4"
            machine.succeed("zfs list p1/keep-me")
            for directory in ["/p1/my-app", "/var/lib/my-app"]:
                assert machine.succeed(f"stat -c '%U %G %a' {directory}").strip() == "my-app my-app 700"
            machine.succeed("setfacl -d -m u::rwx,g::rwx,o::--- /p1/my-app")
            machine.succeed("su -s /bin/sh my-app -c 'umask 0022 && printf deployed > /p1/my-app/deployed'")
            assert machine.succeed("stat -c %a /p1/my-app/deployed").strip() == "660"
            assert machine.succeed("cat /p1/my-app/deployed") == "deployed"
            machine.fail("systemctl is-active emergency.target")

        with subtest("the workload switches to a native ZFS mount with a custom path"):
            machine.wait_for_unit("workload.service")
            machine.fail("findmnt --fstab --mountpoint /p1/moved-data")
            assert machine.succeed("zfs get -H -o value mountpoint p1/moved").strip() == "/p1/moved-data"
            assert machine.succeed("findmnt -n -o SOURCE --mountpoint /p1/moved-data").strip() == "p1/moved"
            assert machine.succeed("cat /p1/moved-data/app/data/deployed") == "deployed"

        with subtest("an unavailable native dataset leaves the underlying filesystem alone"):
            machine.succeed("systemctl stop workload.service var-lib-private-workload.mount")
            machine.succeed("zfs unmount p1/moved")
            machine.fail("findmnt --mountpoint /p1/moved-data")
            machine.fail("systemctl start workload.service")
            machine.fail("test -e /p1/moved-data/app")
            machine.succeed("zfs mount p1/moved")
            machine.succeed("systemctl start workload.service")
            assert machine.succeed("cat /p1/moved-data/app/data/deployed") == "deployed"
      '';
    };
  };
}
