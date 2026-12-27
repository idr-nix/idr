top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.initrd-impermanence = pkgs.testers.runNixOSTest ({hostPkgs, ...}: let
      dataDisk =
        if hostPkgs.stdenv.hostPlatform.isDarwin
        then "/dev/vdc"
        else "/dev/vdb";
    in {
      imports = [
        (lib.modules.importApply ../../testing/arm-image-builder.nix {})
        top.self.modules.nixosTest.nix-store
        top.self.modules.nixosTest.kvm-clock
      ];
      name = "initrd-impermanence";
      globalTimeout = 15 * 60;

      defaults = {
        imports = [
          top.self.modules.nixos.disko
          top.self.modules.nixos.impermanence
          (lib.modules.importApply ../impermanence/impermanence.nix top)
        ];
        virtualisation = {
          emptyDiskImages = [1024];
          memorySize = 2048;
          useBootLoader = true;
          useEFIBoot = true;
          mountHostNixStore = !hostPkgs.stdenv.hostPlatform.isDarwin;
        };
        boot.loader.systemd-boot.enable = true;
        boot.loader.timeout = 0;
        specialisation.impermanent.configuration = {
          environment.persistence."/persist".directories = ["/var/lib/private/keeper"];
          systemd.services.keeper = {
            wantedBy = ["multi-user.target"];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              DynamicUser = true;
              StateDirectory = "keeper";
              ExecStart = "${pkgs.pkgsLinux.coreutils}/bin/touch /var/lib/keeper/started";
            };
          };
        };
      };

      nodes.zfs = {config, ...}: {
        networking.hostId = "deadbeef";
        boot.supportedFilesystems = ["zfs"];
        boot.zfs.devNodes = "/dev";
        environment.systemPackages = [config.boot.zfs.package];
        specialisation.impermanent.configuration = {
          idr.preset.impermanence.rootDataset = "testpool/root";
          virtualisation.fileSystems = {
            "/" = lib.mkForce {
              device = "testpool/root";
              fsType = "zfs";
            };
            "/nix" = {
              device = "testpool/nix";
              fsType = "zfs";
              neededForBoot = true;
            };
            "/persist" = {
              device = "testpool/persist";
              fsType = "zfs";
              neededForBoot = true;
            };
          };
        };
      };

      nodes.btrfs = {pkgs, ...}: {
        environment.systemPackages = [pkgs.btrfs-progs];
        specialisation.impermanent.configuration = {
          idr.preset.impermanence.rootSubvolume = "@root";
          virtualisation.fileSystems = {
            "/" = lib.mkForce {
              device = dataDisk;
              fsType = "btrfs";
              options = ["subvol=@root"];
            };
            "/nix" = {
              device = dataDisk;
              fsType = "btrfs";
              options = ["subvol=@nix"];
              neededForBoot = true;
            };
            "/persist" = {
              device = dataDisk;
              fsType = "btrfs";
              options = ["subvol=@persist"];
              neededForBoot = true;
            };
          };
        };
      };

      testScript = {nodes, ...}: ''
        zfs.start(allow_reboot=True)
        btrfs.start(allow_reboot=True)
        zfs.wait_for_unit("multi-user.target")
        btrfs.wait_for_unit("multi-user.target")

        with subtest("prepare ZFS root without a blank snapshot"):
            zfs.succeed(
                "zpool create -f -o cachefile=none -O mountpoint=none testpool ${dataDisk}",
                "zfs create -o mountpoint=legacy -o compression=lz4 -o xattr=sa "
                "-o idr:test=preserved testpool/root",
                "zfs create -o mountpoint=legacy testpool/nix",
                "zfs create -o mountpoint=legacy testpool/persist",
                "mkdir -p /mnt/root /mnt/nix /mnt/persist",
                "mount -t zfs testpool/root /mnt/root",
                "touch /mnt/root/discard-before-first-boot /mnt/root/.hidden",
                "mkdir /mnt/root/nested && touch /mnt/root/nested/immutable",
                "chattr +i /mnt/root/nested/immutable",
                "mount -t zfs testpool/nix /mnt/nix",
                "echo keep-nix > /mnt/nix/marker",
                "mount -t zfs testpool/persist /mnt/persist",
                "echo keep-zfs > /mnt/persist/marker",
                "umount /mnt/root /mnt/nix /mnt/persist",
            )
            zfs.fail("zfs list testpool/root@blank")

        with subtest("the first reset refuses child filesystems and volumes before changing the pool"):
            def check_refused():
                inventory = "zfs list -H -r -t all -o name,guid testpool"
                before = zfs.succeed(inventory)
                output = zfs.fail("${nodes.zfs.specialisation.impermanent.configuration.boot.initrd.systemd.services.initrd-rollback-root.serviceConfig.ExecStart} 2>&1")
                assert "child datasets" in output, output
                assert zfs.succeed(inventory) == before

            zfs.succeed("zfs rename testpool/persist testpool/root/persist", "zfs snapshot testpool/root/persist@keep")
            check_refused()
            zfs.succeed("zfs rename testpool/root/persist testpool/persist", "zfs create -V 8M testpool/root/data")
            check_refused()
            zfs.succeed("zfs destroy testpool/root/data")

        with subtest("prepare Btrfs root and persistent sibling subvolumes"):
            btrfs.succeed(
                "mkfs.btrfs -f ${dataDisk}",
                "mkdir -p /mnt/root",
                "mount ${dataDisk} /mnt/root",
                "btrfs subvolume create /mnt/root/@root",
                "btrfs subvolume create /mnt/root/@root/nested",
                "btrfs subvolume create /mnt/root/@root/nested/child",
                "btrfs subvolume create /mnt/root/@nix",
                "btrfs subvolume create /mnt/root/@persist",
                "touch /mnt/root/@root/discard-before-first-boot /mnt/root/@root/.hidden",
                "echo nested > /mnt/root/@root/nested/child/marker",
                "echo keep-btrfs > /mnt/root/@persist/marker",
                "echo keep-nix > /mnt/root/@nix/marker",
                "umount /mnt/root",
            )

        for machine, system in [
            (zfs, "${nodes.zfs.specialisation.impermanent.configuration.system.build.toplevel}"),
            (btrfs, "${nodes.btrfs.specialisation.impermanent.configuration.system.build.toplevel}"),
        ]:
            with subtest(f"{machine.name}: first real initrd reset boots the installed system"):
                machine.succeed(
                    f"nix-env --profile /nix/var/nix/profiles/system --set {system}",
                    f"{system}/bin/switch-to-configuration boot",
                    "sync",
                )
                machine.reboot()
                machine.wait_for_unit("multi-user.target")
                machine.succeed(
                    "test ! -e /discard-before-first-boot",
                    "test ! -e /.hidden",
                    "test ! -e /nested",
                    'test "$(cat /nix/marker)" = keep-nix',
                    f'test "$(cat /persist/marker)" = keep-{machine.name}',
                )
                if machine is zfs:
                    machine.succeed(
                        "zfs list testpool/root@blank",
                        'test "$(zfs get -H -o value mountpoint testpool/root)" = legacy',
                        'test "$(zfs get -H -o value compression testpool/root)" = lz4',
                        'test "$(zfs get -H -o value xattr testpool/root)" = sa',
                        'test "$(zfs get -H -o value idr:test testpool/root)" = preserved',
                    )
                    assert machine.succeed("zfs list -H -o name -r testpool").splitlines() == [
                        "testpool", "testpool/nix", "testpool/persist", "testpool/root",
                    ]

            with subtest(f"{machine.name}: DynamicUser state survives activation and permission repair"):
                private = "/persist/var/lib/private /var/lib/private"
                def check_private():
                    machine.wait_for_unit("keeper.service")
                    assert machine.succeed(f"stat -c %u:%g:%a {private}").split() == ["0:0:700"] * 2
                    machine.succeed("test -f /persist/var/lib/private/keeper/started")
                check_private()
                machine.succeed("touch /var/lib/private/keeper/preserved", f"chmod 0755 {private}")
                for _ in range(2):
                    machine.succeed(f"{system}/bin/switch-to-configuration test", "systemctl restart keeper")
                    check_private()

            with subtest(f"{machine.name}: later boots reset root while preserving state"):
                machine.succeed("touch /discard-on-reboot /.hidden-on-reboot")
                if machine is btrfs:
                    machine.succeed("btrfs subvolume create /nested")
                    machine.succeed("btrfs subvolume create /nested/child")
                else:
                    machine.succeed("mkdir -p /nested/child", "zfs create testpool/root/child")
                machine.succeed("touch /nested/child/marker", "sync")
                machine.reboot()
                machine.wait_for_unit("multi-user.target")
                check_private()
                machine.succeed("test -f /var/lib/private/keeper/preserved")
                machine.succeed(
                    "test ! -e /discard-on-reboot",
                    "test ! -e /.hidden-on-reboot",
                    "test ! -e /nested",
                    'test "$(cat /nix/marker)" = keep-nix',
                    f'test "$(cat /persist/marker)" = keep-{machine.name}',
                )
                if machine is zfs:
                    machine.succeed("zfs list testpool/root/child testpool/persist@keep")
      '';
    });
  };
}
