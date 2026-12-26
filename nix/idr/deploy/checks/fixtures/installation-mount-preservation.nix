{
  pkgs,
  diskoModule,
}: let
  disk = "/dev/vdb";
  filesystem = {
    type = "filesystem";
    format = "ext4";
    mountpoint = "/";
  };
  layout = content: groups:
    (pkgs.nixos {
      imports = [diskoModule];
      system.stateVersion = "26.11";
      disko.enableConfig = false;
      disko.devices.lvm_vg = groups;
      disko.devices.disk.existing = {
        type = "disk";
        device = disk;
        content = {
          type = "gpt";
          partitions.root = {
            size = "100%";
            inherit content;
          };
        };
      };
    }).config.system.build;
  encrypted = layout {
    type = "luks";
    name = "installation-preservation";
    passwordFile = "/run/installation-test-key";
    extraFormatArgs = ["--pbkdf" "pbkdf2" "--pbkdf-force-iterations" "1000"];
    content = filesystem;
  } {};
  volumes =
    layout {
      type = "lvm_pv";
      vg = "install";
    } {
      install = {
        type = "lvm_vg";
        lvs.root = {
          size = "100%";
          content = filesystem;
        };
      };
    };
  installation = diskoMode: scripts:
    (import ../../../../scripts/idr-anywhere.nix {
      inherit diskoMode;
      nonInteractive = true;
      expectedDisks = [disk];
      projectRoot = "/unused";
      node = "test-machine";
      flake = {
        inputs.nixpkgs = {
          inherit (pkgs) lib;
          legacyPackages.${pkgs.stdenv.hostPlatform.system} = pkgs;
        };
        deploy.nodes.test-machine.profiles.system.path.idr.meta =
          scripts
          // {
            system = pkgs.stdenv.hostPlatform.system;
            nixSettings = {};
            disko.disks.root.path = disk;
          };
      };
    }).system.build;
  mounting = installation "mount" {
    inherit (encrypted) mountScript mountScriptNoDeps;
    formatMount = throw "Mount-only installation must not evaluate formatting";
    diskoScript = throw "Mount-only installation must not evaluate the wipe fallback";
  };
  wiping = installation "wipe" {
    inherit (encrypted) diskoScript;
    formatMount = throw "An explicit wipe must skip best-effort formatting";
  };
in
  pkgs.testers.runNixOSTest {
    name = "installation-mount-preservation";
    globalTimeout = 15 * 60;

    nodes.machine = {
      virtualisation = {
        emptyDiskImages = [256];
        memorySize = 1024;
      };
      boot.kernelModules = ["dm-crypt"];
      environment.systemPackages = with pkgs; [cryptsetup util-linux e2fsprogs lvm2];
    };

    testScript = ''
      start_all()
      machine.wait_for_unit("multi-user.target")

      def fingerprint():
          return machine.succeed(
              "sfdisk --dump ${disk}; "
              "cryptsetup luksDump --dump-json-metadata ${disk}1"
          )

      def close():
          machine.succeed("umount /mnt", "cryptsetup close installation-preservation")

      with subtest("prepare an existing encrypted filesystem with persisted data"):
          machine.succeed(
              "printf test-key > /run/installation-test-key",
              "${encrypted.diskoScript}",
              "printf 'preserve existing data\\n' > /mnt/persisted-marker",
              "sync",
          )
          before = fingerprint()
          close()

      for script in [
          "${mounting.mountScript}",
          "${mounting.mountScriptNoDeps}",
      ]:
          with subtest(f"{script}: mount existing data without changing disk or LUKS metadata"):
              machine.succeed(script)
              assert machine.succeed("cat /mnt/persisted-marker") == "preserve existing data\n"
              assert fingerprint() == before
              close()

          with subtest(f"{script}: wrong unlock key fails without formatting or wipe fallback"):
              machine.succeed("printf wrong-key > /run/installation-test-key")
              machine.fail(script)
              assert fingerprint() == before
              machine.fail("test -e /dev/mapper/installation-preservation")
              machine.succeed("printf test-key > /run/installation-test-key", script)
              assert machine.succeed("cat /mnt/persisted-marker") == "preserve existing data\n"
              close()

      with subtest("default formatting can reuse the same encrypted filesystem"):
          machine.succeed("${(installation "disko" encrypted).diskoScript}")
          assert machine.succeed("cat /mnt/persisted-marker") == "preserve existing data\n"
          close()

      with subtest("an explicit wipe replaces even a matching filesystem"):
          old = machine.succeed("cryptsetup luksUUID ${disk}1")
          machine.succeed("${wiping.diskoScript}")
          assert machine.succeed("cryptsetup luksUUID ${disk}1") != old
          machine.fail("test -e /mnt/persisted-marker")
          close()

      with subtest("an unattended LVM signature prompt falls back to a clean disk"):
          # vgcreate encounters the old LUKS signature. A queued answer on the
          # installer's terminal must not authorize it to wipe the signature.
          output = machine.succeed(
              "printf 'y\\n' | timeout 45s script -qec '${(installation "disko" volumes).diskoScript}' /dev/null"
          )
          assert "Wipe it?" in output and "Aborted wiping" in output and "Retrying with a full disk wipe" in output, output
          machine.succeed('test /dev/install/root -ef "$(findmnt -n -M /mnt -o SOURCE)"')
    '';
  }
