top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guest = pkgs.pkgsLinux;
    sleep = "${guest.coreutils}/bin/sleep";
    previousHelper = guest.runCommand "previous-idr-shared-mounts" {} ''
      cp ${lib.getExe (guest.callPackage ../mounts {})} "$out"
    '';
    # Evaluate with ordinary NixOS service discovery. The test VM
    # disables some of the units that depend on users.groups.
    fixture =
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit (guest.stdenv.hostPlatform) system;
        modules =
          (with top.self.modules.nixos; [sops secrets systemd])
          ++ [
            {
              system.stateVersion = "26.11";
              system.services = {
                owner = {
                  process.argv = ["/bin/true"];
                  systemd.service.enable = false;
                  idr.sharedMounts.jobs = {
                    source = "/srv/jobs";
                    create.enable = true;
                  };
                };
                reader = {
                  process.argv = ["/bin/true"];
                  idr.dataDirs.default.path = "/srv/jobs";
                  idr.stateDirectories.default = "/var/lib/reader";
                  systemd.service.serviceConfig.StateDirectory = "reader";
                  systemd.service.serviceConfig.RestrictAddressFamilies = ["~AF_UNIX"];
                  idr.sharedMounts = {
                    jobs = {};
                    nested.source = "/srv/jobs/private";
                  };
                };
              };
            }
          ];
      }).config;
    errors = map (a: a.message) (lib.filter (a: !a.assertion) fixture.assertions);
    checked = assert lib.any (lib.hasInfix "overlapping targets in reader") errors;
    assert lib.any (lib.hasInfix "reader needs AF_UNIX") errors;
    assert lib.any (lib.hasInfix "managed source /srv/jobs overlaps") errors;
      pkgs.testers.runNixOSTest;
  in {
    checks.shared-mounts = checked {
      name = "shared-mounts";
      nodes.machine = let
        bin = "${guest.coreutils}/bin";
        launched = {process.argv = [sleep "infinity"];};
        worker = lib.recursiveUpdate launched {
          systemd.service.serviceConfig = {
            DynamicUser = true;
            PrivateTmp = true;
            ProtectSystem = "strict";
            RestrictAddressFamilies = ["AF_UNIX"];
            CapabilityBoundingSet = "";
          };
        };
      in {
        imports = with top.self.modules.nixos; [sops secrets systemd];
        environment.systemPackages = [guest.acl];
        systemd.tmpfiles.rules = [
          "d /srv/red 0755 root root -"
          "f /srv/red/value 0644 root root - red"
          "f /srv/old-swap/value 0644 root root - red"
          "f /srv/new-swap/value 0644 root root - mounted"
          "d /srv/red/child 0755 root root -"
          "d /srv/red/host 0755 root root -"
          "d /srv/managed 0700 root root -"
          "a+ /srv/managed - - - - u:nobody:rwx,g::---"
          "d /var/lib/backend/other 0755 root root -"
          "f /var/lib/backend/other/value 0644 root root - other"
          "d /srv/red/work 0755 root root -"
          "d /var/lib/backend 0755 root root -"
          "f /var/lib/backend/value 0644 root root - mounted"
          "d /srv/disk-image/work 0755 root root -"
          "f /srv/disk-image/work/value 0644 root root - cold"
          "d /srv/cold/work 0755 root root -"
          "f /srv/cold/work/value 0644 root root - underlying"
          "f /run/blocked 0644 root root -"
        ];
        systemd.mounts = [
          {
            what = "/srv/disk-image";
            where = "/srv/cold";
            type = "none";
            options = "bind";
          }
        ];
        idr.mountProviders."/srv/disk".unit = "disk.service";
        systemd.services.disk = {
          unitConfig.StopWhenUnneeded = true;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${guest.util-linux}/bin/mount --mkdir --bind /var/lib/backend /srv/disk";
            ExecStop = "${guest.util-linux}/bin/umount /srv/disk";
          };
        };
        system.services = {
          late = worker;
          handover = lib.recursiveUpdate worker {
            idr.sharedMounts.swap = {
              source = "/srv/old-swap";
              create.enable = true;
              target = "/run/swap";
              onChange = "restart";
            };
            systemd.service.serviceConfig = {
              StateDirectory = "handover";
              ExecStop = "${bin}/cp /run/swap/value /var/lib/handover/stop";
              ExecStopPost = "${bin}/cp /run/swap/value /var/lib/handover/post";
            };
          };
          storage = lib.recursiveUpdate worker {
            idr.sharedMounts.disk = {
              source = "/srv/disk";
              requiredMount = "/srv/disk";
              target = "/run/volume";
            };
            systemd.service.serviceConfig = {
              StateDirectory = "storage";
              ExecStartPre = "${bin}/cat /run/volume/value";
              ExecStopPost = "${bin}/cp /run/volume/value /var/lib/storage/closed";
            };
          };
          writer = lib.recursiveUpdate launched {
            idr.sharedMounts.cache = {
              source = "/srv/red";
              target = "/run/cache";
              propagation = "bidirectional";
              units.read = {};
              units.remember.onChange = "restart";
            };
            systemd.services.remember.serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = "${bin}/true";
              ExecStop = "${bin}/cp /run/cache/value /run/remember";
            };
            systemd.services.read.serviceConfig = {
              Type = "oneshot";
              ExecStart = "${bin}/cat /run/cache/value";
              DynamicUser = true;
            };
          };
          reader = lib.recursiveUpdate worker {
            idr.sharedMounts.cache = {
              source = lib.mkDefault "/missing";
              target = "/run/read";
              onChange = "reload";
            };
            systemd.service.serviceConfig = {
              StateDirectory = "reader";
              IgnoreSIGPIPE = false;
              ExecCondition = "${bin}/test -f /run/read/value";
              ExecStartPre = [
                "+${bin}/test -f /run/read/value"
                "${bin}/cp /run/read/value /var/lib/reader/pre"
              ];
              ExecStartPost = "${bin}/cp /run/read/value /var/lib/reader/post";
              ExecReload = "${bin}/cp /run/read/value /var/lib/reader/reload";
              ExecStop = "${bin}/cp /run/read/value /var/lib/reader/stop";
              ExecStopPost = "${bin}/cp /run/read/value /var/lib/reader/stopped";
            };
          };
          cwd = lib.recursiveUpdate worker {
            idr.sharedMounts.cache.target = "/run/cwd";
            systemd.service.serviceConfig.WorkingDirectory = "/run/cwd/work";
          };
          temporary = lib.recursiveUpdate worker {
            idr.sharedMounts.cache.target = "/tmp/private";
            systemd.service.serviceConfig.ExecStartPre = "${bin}/test -f /tmp/private/value";
          };
          separate = lib.recursiveUpdate worker {
            idr.sharedMounts.another.source = "/srv/red";
            systemd.service.serviceConfig.StateDirectory = "separate";
          };
          host = lib.recursiveUpdate launched {
            idr.sharedMounts.host = {
              source = "/srv/red";
              target = "/run/export";
              scope = "host";
              propagation = "bidirectional";
            };
          };
          first = lib.recursiveUpdate worker {
            idr.sharedMounts.files = {
              source = "/srv/managed";
              create.enable = true;
            };
            systemd.service.serviceConfig.ExecStartPre = "${bin}/touch /srv/managed/data";
          };
          second = lib.recursiveUpdate worker {
            idr.sharedMounts.files.target = "/run/shared/files";
            systemd.service.after = ["first.service"];
            systemd.service.serviceConfig.ExecStartPre = "${bin}/test -w /run/shared/files/data";
          };
        };
        specialisation.previous.configuration = {
          systemd.services.idr-shared-mounts.serviceConfig.ExecStart = lib.mkForce "${previousHelper} serve /etc/idr-shared-mounts.json";
          systemd.services.idr-shared-mounts-apply.serviceConfig.ExecStart = lib.mkForce "${previousHelper} apply /etc/idr-shared-mounts.json";
          # Keep the reader running on the way in. Its outgoing stop hook
          # activates the previous server after the switch decides what to stop.
          systemd.services.reader.restartIfChanged = false;
          systemd.packages = [
            (guest.writeTextDir "lib/systemd/system/reader.service.d/99-previous.conf" ''
              [Service]
              ExecStop=
              ExecStopPost=
              ExecStopPost=${previousHelper} exec s - ${bin}/cp /run/read/value /var/lib/reader/previous
            '')
          ];
        };
        specialisation.empty.configuration.system.services = lib.mkForce {writer = launched;};
        specialisation.blocked.configuration.system.services.separate.idr.sharedMounts.another.target = "/run/blocked/view";
        specialisation.blue.configuration.systemd.tmpfiles.rules = [
          "d /srv/blue 0755 root root -"
          "f /srv/blue/value 0644 root root - blue"
          "d /srv/blue/work 0755 root root -"
        ];
        specialisation.blue.configuration.system.services = {
          handover.idr.sharedMounts.swap.source = lib.mkForce "/srv/new-swap";
          separate.idr.sharedMounts.another = {
            source = lib.mkForce "/srv/cold/work";
            target = "/var/lib/separate/shared";
          };
          storage.idr.sharedMounts.disk.source = lib.mkForce "/srv/disk/other";
          writer.idr.sharedMounts.cache.source = lib.mkForce "/srv/blue";
          first.idr.sharedMounts.files.create.defaultAcl = false;
          late.idr.sharedMounts.cache.target = "/run/late";
        };
      };
      testScript = ''
        import json
        import signal
        from datetime import timedelta

        machine.wait_for_unit("multi-user.target")
        for unit in ["writer", "reader", "cwd", "separate", "host", "first", "second", "storage", "late", "temporary"]:
            machine.wait_for_unit(unit + ".service", timeout=20)


        def pid(unit):
            return machine.succeed(f"systemctl show -p MainPID --value {unit}").strip()


        def inside(unit, command):
            return f"nsenter -t {pid(unit)} -m -- {command}"


        def value(unit, target):
            return machine.succeed(inside(unit, f"cat /run/{target}/value")).strip()


        def group_key(unit):
            plan = json.loads(machine.succeed("cat /etc/idr-shared-mounts.json"))
            return next(iter(plan[f"{unit}.service"].values()))["key"]


        red = "/run/booted-system/bin/switch-to-configuration test"
        blue = "/run/booted-system/specialisation/blue/bin/switch-to-configuration test"

        with subtest("each command sees the shared tree in its own sandbox"):
            machine.succeed("systemctl start writer-read.service")
            assert machine.succeed("cat /var/lib/reader/pre /var/lib/reader/post") == "redred"
            assert machine.succeed(f"readlink /proc/{pid('cwd')}/cwd").strip() == "/run/cwd/work"
            machine.succeed("test $(stat -c %a /srv/managed/data) = 660")
            assert 55000 <= int(machine.succeed("stat -c %g /srv/managed/data")) <= 59999
            machine.fail("test -e /run/cache/value")
            machine.fail("getfacl -cp /srv/managed | grep nobody")
            assert value("storage", "volume") == "mounted"

        with subtest("the launched program inherits the unit's IgnoreSIGPIPE setting"):
            for unit, expected in [("writer", True), ("reader", False)]:
                main = pid(unit)
                machine.wait_until_succeeds(f"test /proc/{main}/exe -ef ${sleep}", timeout=timedelta(seconds=10))
                status = machine.succeed(f"grep '^SigIgn:' /proc/{main}/status")
                ignored = int(status.split()[1], 16)
                assert bool(ignored & (1 << (signal.SIGPIPE - 1))) == expected, unit

        with subtest("updating an active helper keeps its socket and consumers running"):
            machine.succeed("systemctl start writer-remember")
            states = "systemctl show -p ActiveState -p InvocationID --value idr-shared-mounts.socket writer reader writer-remember"
            before = machine.succeed(states)
            assert before.split().count("active") == 4
            machine.succeed("systemctl is-active idr-shared-mounts.service")
            machine.succeed("/run/booted-system/specialisation/previous/bin/switch-to-configuration test")
            assert machine.succeed(states) == before
            assert value("writer", "cache") == "red"
            machine.fail("systemctl is-active idr-shared-mounts.service")

        with subtest("a stop hook can activate the outgoing helper during an upgrade"):
            reader = pid("reader")
            machine.succeed("rm /var/lib/reader/post")
            machine.succeed(red)
            assert pid("reader") not in ["0", reader]
            assert machine.succeed("cat /var/lib/reader/previous /var/lib/reader/post") == "redred"
            machine.succeed("systemctl stop writer-remember", "rm /run/remember")

        with subtest("a blocked group does not stall unrelated services"):
            lock = "/run/idr-shared-mounts/lock-" + group_key("writer")
            machine.succeed(f"systemd-run --unit=hold-lock flock {lock} ${sleep} infinity")
            machine.wait_until_fails(f"flock -n {lock} true", timeout=15)
            machine.succeed("systemctl start --no-block writer-read.service")
            machine.wait_until_succeeds("systemctl show writer-read -p ActiveState --value | grep -x activating")
            machine.succeed("timeout 10 systemctl restart second")
            # An update retires the listener while the blocked mount goes on.
            machine.succeed("systemctl kill --kill-whom=main idr-shared-mounts.service", "timeout 10 systemctl restart second")
            machine.succeed("systemctl stop hold-lock.service")
            machine.wait_until_succeeds("systemctl show writer-read -p ActiveState --value | grep -x inactive")

        with subtest("a provider restarts only after the last shutdown hook"):
            original = pid("storage")
            machine.succeed("systemctl restart disk")
            machine.wait_for_unit("storage.service", timeout=20)
            assert original != pid("storage")
            assert machine.succeed("cat /var/lib/storage/closed") == "mounted"
            machine.succeed("systemctl stop storage")
            machine.wait_until_fails("mountpoint /srv/disk", timeout=20)

        with subtest("a private tree survives idle periods and receives host mounts"):
            machine.succeed(inside("writer", "mount -t tmpfs tmpfs /run/cache/child"))
            machine.succeed(inside("reader", "mountpoint /run/read/child"))
            machine.fail("mountpoint /srv/red/child", inside("separate", "mountpoint /srv/red/child"))
            machine.fail(blue)
            assert value("writer", "cache") == "red"
            machine.succeed("systemctl stop writer reader cwd temporary")
            machine.fail(blue)
            machine.succeed("systemctl start writer reader cwd temporary")
            machine.wait_until_succeeds(inside("writer", "mountpoint /run/cache/child"))
            machine.succeed(inside("writer", "umount /run/cache/child"))
            machine.fail(inside("reader", "mountpoint /run/read/child"))
            machine.fail(inside("reader", "grep ' /run/read .*shared:' /proc/self/mountinfo"))
            machine.succeed(inside("reader", "mount -t tmpfs tmpfs /run/read/child"))
            machine.fail(inside("writer", "mountpoint /run/cache/child"), "mountpoint /srv/red/child")
            machine.succeed(inside("reader", "umount /run/read/child"))
            machine.succeed(inside("host", "mount -t tmpfs tmpfs /run/export/host"))
            machine.succeed("mountpoint /srv/red/host", inside("reader", "mountpoint /run/read/host"))
            machine.succeed("umount /srv/red/host")

        with subtest("a failed move preserves the old view"):
            separate = pid("separate")
            machine.fail("/run/booted-system/specialisation/blocked/bin/switch-to-configuration test")
            machine.succeed(inside("separate", "mountpoint /srv/red"))
            machine.succeed(inside("separate", "grep -x red /srv/red/value"))

        with subtest("live changes honor the individual change policies"):
            machine.fail("mountpoint /srv/cold")
            machine.succeed("systemctl start storage writer-remember")
            storage = pid("storage")
            writer, reader, cwd, late = map(pid, ["writer", "reader", "cwd", "late"])
            machine.succeed(blue)
            assert writer == pid("writer") and reader == pid("reader")
            assert storage == pid("storage") and value("storage", "volume") == "other"
            assert machine.succeed("cat /var/lib/handover/stop /var/lib/handover/post") == "redred"
            assert machine.succeed("cat /run/remember") == "red"
            machine.wait_until_succeeds(inside("handover", "grep -x mounted /run/swap/value"))
            machine.succeed("mountpoint /srv/cold")
            assert separate == pid("separate")
            machine.succeed(inside("separate", "grep -x cold /var/lib/separate/shared/value"))
            assert cwd != pid("cwd") and late != pid("late")
            assert value("writer", "cache") == value("reader", "read") == "blue"
            assert machine.succeed("cat /var/lib/reader/reload") == "blue"
            machine.wait_until_succeeds(inside("late", "test -f /run/late/value"))
            late = pid("late")
            machine.succeed("umask 077 && touch /srv/managed/private")
            machine.succeed("test $(stat -c %a /srv/managed/private) = 600")
            machine.succeed(inside("temporary", "grep -x blue /tmp/private/value"))

        with subtest("a filesystem stop releases its private pin"):
            pin = "/run/idr-shared-mounts/pins/" + group_key("separate")
            machine.succeed(f"mountpoint {pin}-*", "systemctl stop srv-cold.mount")
            machine.fail(f"mountpoint {pin}-*", "systemctl is-active separate")
            machine.succeed("systemctl start separate")

        with subtest("a replacement at the same path reaches the running services"):
            machine.succeed("mv /srv/blue /srv/old", "mkdir -p /srv/blue/work", "printf new > /srv/blue/value")
            machine.succeed(blue)
            assert writer == pid("writer") and reader == pid("reader")
            assert value("writer", "cache") == value("reader", "read") == "new"
            assert machine.succeed("cat /var/lib/reader/reload") == "new"
            assert machine.succeed("cat /srv/old/value") == "blue"
            assert machine.succeed("cat /run/remember") == "blue"

        with subtest("a busy view stays usable and the next switch finishes the swap"):
            machine.succeed(inside("writer", "sh -c 'exec 4</run/cache/value && echo $$ > /run/holder && exec sleep infinity' >/dev/null 2>&1 &"))
            machine.wait_until_succeeds("test -s /run/holder")
            machine.fail(red)
            assert writer == pid("writer") and value("writer", "cache") == "new"
            machine.succeed("kill $(cat /run/holder)")
            machine.succeed(red)
            assert writer == pid("writer") and value("writer", "cache") == "red"
            assert late == pid("late")
            machine.fail(inside("late", "test -e /run/late/value"))
            assert machine.succeed(inside("writer", "grep -c ' /run/cache ' /proc/self/mountinfo")).strip() == "2"
            machine.succeed("systemctl stop reader")
            assert machine.succeed("cat /var/lib/reader/stop /var/lib/reader/stopped") == "redred"

        with subtest("a source switch replaces a private anchor on a bidirectional view"):
            machine.succeed(inside("writer", "mount --make-rprivate /run"))
            machine.fail(inside("writer", "grep ' /run/cache .*shared:' /proc/self/mountinfo"))
            machine.succeed(blue)
            assert pid("writer") != writer
            machine.wait_until_succeeds(inside("writer", "grep -x new /run/cache/value"))
            assert machine.succeed(inside("writer", "grep -c ' /run/cache .*shared:' /proc/self/mountinfo")).strip() == "2"

        with subtest("a consumer that fails to restart with the new tree fails the switch"):
            machine.succeed(
                "mkdir -p /run/systemd/system/cwd.service.d",
                "printf '[Service]\\nExecStartPre=${guest.coreutils}/bin/false\\n' > /run/systemd/system/cwd.service.d/broken.conf",
            )
            machine.fail(red)
            machine.succeed("rm -r /run/systemd/system/cwd.service.d", red)
            machine.wait_for_unit("cwd.service", timeout=20)

        with subtest("shutdown activates the idle helper for the final stop hooks"):
            machine.succeed("systemctl start reader", "rm /var/lib/reader/stopped")
            machine.wait_until_fails("systemctl is-active idr-shared-mounts.service", timeout=20)
            machine.shutdown()
            machine.start()
            machine.wait_for_unit("reader.service")
            assert machine.succeed("cat /var/lib/reader/stopped") == "red"

        with subtest("removing the last group preserves a running unit"):
            writer = pid("writer")
            machine.wait_until_fails("systemctl is-active idr-shared-mounts.service", timeout=20)
            machine.succeed("/run/booted-system/specialisation/empty/bin/switch-to-configuration test")
            assert writer == pid("writer")
            machine.fail(inside("writer", "mountpoint /run/cache"))
            machine.succeed("test -d /run/cache", "test -z \"$(ls /run/idr-shared-mounts/pins)\"")
      '';
    };
  };
}
