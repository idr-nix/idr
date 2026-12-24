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
      }: {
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
        specialisation.updated.configuration = {
          containers.example.config.services.nginx.virtualHosts.localhost.root =
            lib.mkForce (pkgs.writeTextDir "index.html" "updated container page");
          idr.preset.base.serialConsole.device = lib.mkIf legacySerial (lib.mkForce "ttyS2");
        };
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
      '';
    };
  };
}
