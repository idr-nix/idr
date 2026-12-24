top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    # ARM's virt machine has neither ISA serial ports nor phantom ones.
    legacySerial = pkgs.stdenv.hostPlatform.isx86_64;
  in {
    checks.preset-container-restart = pkgs.testers.runNixOSTest {
      imports = [
        (lib.modules.importApply ./fixtures/preset-container-fixture.nix {inherit top;})
      ];

      name = "preset-container-restart";

      nodes.machine = {
        config,
        pkgs,
        ...
      }: let
        probe = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${pkgs.coreutils}/bin/touch /run/started-%i";
        };
      in {
        idr.preset.base.reloadContainersWhenPossible = false;
        # A UART behind ttyS1. The kernel also creates ttyS2, without one.
        virtualisation.qemu.options = lib.optionals legacySerial [
          "-chardev null,id=uart"
          "-device isa-serial,chardev=uart,index=1"
        ];
        idr.preset.base.serialConsole.device = lib.mkIf legacySerial "ttyS1";
        # The kernel takes one serial console, and the test driver's is ttyS0.
        # Start the getty as systemd-getty-generator does for a console.
        systemd.targets.getty.wants = lib.optional legacySerial "serial-getty@${config.idr.preset.base.serialConsole.device}.service";
        containers.example.config.services.nginx = {
          enable = true;
          virtualHosts.localhost = {
            listen = [
              {
                addr = "127.0.0.1";
                port = 8080;
              }
            ];
            root = pkgs.writeTextDir "index.html" "initial container page";
          };
        };
        systemd.services."probe@".serviceConfig = probe;
        # This drop-in survives the removal of its template.
        systemd.services."retired@orphan" = {
          overrideStrategy = "asDropin";
          environment.INSTANCE = "orphan";
        };
        specialisation = lib.genAttrs ["updated" "interrupted"] (revision: {
          configuration = {
            containers.example.config.services.nginx.virtualHosts.localhost.root =
              lib.mkForce (pkgs.writeTextDir "index.html" "updated container page");
            idr.preset.base.serialConsole.device = lib.mkIf legacySerial (lib.mkForce "ttyS2");

            systemd.targets.retired.wantedBy = ["multi-user.target"];
            systemd.services."retired@" = {
              serviceConfig = probe;
              restartTriggers = [revision];
            };
            systemd.services."retired@orphan".wantedBy = ["multi-user.target"];
            systemd.services."probe@".restartTriggers = [revision];
            systemd.services."probe@managed" = {
              overrideStrategy = "asDropin";
              wantedBy = ["multi-user.target"];
              # Hold the switch in the stop phase after recording all three lists.
              before = ["probe@manual.service"];
              serviceConfig.ExecStop = "${pkgs.coreutils}/bin/cat /run/hold-stop";
            };
            systemd.services."probe@restart" = {
              wantedBy = ["multi-user.target"];
              restartTriggers = [revision];
              stopIfChanged = false;
              serviceConfig = probe;
            };
            systemd.services."probe@reload" = {
              wantedBy = ["multi-user.target"];
              reloadTriggers = [revision];
              serviceConfig = probe // {ExecReload = "${pkgs.coreutils}/bin/true";};
            };
          };
        });
      };

      testScript = ''
        start_all()
        machine.wait_for_unit("container@example.service")
        machine.wait_until_succeeds("curl --fail --silent http://127.0.0.1:8080/")
        assert machine.succeed("curl --fail --silent http://127.0.0.1:8080/") == "initial container page"
        leader = machine.succeed("machinectl show example -p Leader --value").strip()
        assert leader not in ["", "0"]

        with subtest("the host keeps time for itself and its containers"):
            machine.wait_for_unit("clock.service")
            machine.wait_for_unit("clock-sources.service")
            machine.fail("systemctl is-active systemd-timesyncd.service")
            machine.succeed("nixos-container run example -- test ! -e /etc/systemd/system/clock.service")

        ${lib.optionalString legacySerial ''
          with subtest("run a getty on a serial port that exists"):
              machine.wait_until_succeeds("pgrep -xa agetty | grep -F ttyS1")
        ''}
        with subtest("use the upstream container restart behavior when reloading is disabled"):
            machine.succeed(
                "/run/current-system/specialisation/updated/bin/switch-to-configuration test",
                timeout=300,
            )
            machine.wait_until_succeeds(
                "test \"$(curl --fail --silent http://127.0.0.1:8080/)\" = 'updated container page'"
            )
            updated_leader = machine.succeed("machinectl show example -p Leader --value").strip()
            assert updated_leader not in ["", "0", leader]

        ${lib.optionalString legacySerial ''
          with subtest("skip the getty of a serial port that does not exist"):
              # Type=idle can report active before ExecCondition has run.
              machine.wait_until_succeeds("systemctl show serial-getty@ttyS2.service -p Result --value | grep -Fx exec-condition")
              getty = machine.succeed(
                  "systemctl show serial-getty@ttyS2.service -p ActiveState,ConditionResult,NRestarts,Result"
              )
              assert set(getty.split()) == {
                  "ActiveState=inactive", "ConditionResult=no", "NRestarts=0", "Result=exec-condition",
              }, getty
              failed = machine.succeed("systemctl list-units --failed --plain --no-legend")
              assert failed == "", failed
        ''}

        with subtest("interrupt a switch with service starts, restarts and reloads pending"):
            machine.succeed(
                "systemctl start probe@manual.service",
                "rm /run/started-{manual,managed,restart,reload,orphan}",
                "mkfifo /run/hold-stop",
                "/run/booted-system/specialisation/interrupted/bin/switch-to-configuration test "
                "</dev/null >/run/interrupted.log 2>&1 & echo $! > /run/switch.pid",
            )
            machine.wait_until_succeeds(
                "systemctl show probe@managed.service -p ActiveState --value | grep -Fx deactivating"
            )
            machine.succeed(
                "kill -KILL $(cat /run/switch.pid)",
                "echo release > /run/hold-stop",
                "grep -Fx retired.target /run/nixos/start-list",
                "grep -Fx retired@orphan.service /run/nixos/start-list",
                "grep -Fx probe@managed.service /run/nixos/start-list",
                "grep -Fx probe@manual.service /run/nixos/start-list",
                "grep -Fx probe@restart.service /run/nixos/restart-list",
                "grep -Fx probe@reload.service /run/nixos/reload-list",
                timeout=15,
            )
            machine.wait_until_succeeds(
                "systemctl show probe@managed.service -p ActiveState --value | grep -Fx inactive"
            )
            machine.fail("systemctl is-active probe@manual.service")

        with subtest("return to the booted system and recover only the manual instance"):
            switch = "/run/booted-system/bin/switch-to-configuration"
            machine.succeed(
                "cp /run/nixos/start-list /run/before-dry",
                f"{switch} dry-activate",
                "cmp /run/before-dry /run/nixos/start-list",
                f"{switch} test",
                "systemctl is-active probe@manual.service",
                "test -f /run/started-manual",
            )
            for instance in ["managed", "restart", "reload"]:
                machine.succeed(f"test ! -e /run/started-{instance}")
                machine.fail(f"systemctl is-active probe@{instance}.service")
            machine.wait_until_succeeds(
                "test \"$(curl --fail --silent http://127.0.0.1:8080/)\" = 'initial container page'"
            )
      '';
    };
  };
}
