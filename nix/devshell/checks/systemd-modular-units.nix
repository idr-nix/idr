top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.systemd-modular-units = pkgs.testers.runNixOSTest {
      name = "systemd-modular-units";

      nodes.machine = {
        imports = with top.self.modules.nixos; [sops secrets systemd];
        system.services.probe = {
          process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
          systemd.timers.tick = {
            wantedBy = ["timers.target"];
            timerConfig.OnActiveSec = "1s";
          };
          systemd.services.tick.serviceConfig = {
            Type = "oneshot";
            ExecStart = "${lib.getExe' pkgs.coreutils "touch"} /run/probe-tick";
          };
          # A sub-service's units also carry its name.
          services.child = {config, ...}: {
            process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
            systemd.service.environment.UNIT = config.systemd.unitName;
            systemd.paths.marker = {
              wantedBy = ["paths.target"];
              pathConfig.PathExists = "/run/probe-trigger";
            };
            systemd.services.marker.serviceConfig = {
              Type = "oneshot";
              # Consumes the trigger.
              ExecStart = "${lib.getExe' pkgs.coreutils "mv"} /run/probe-trigger /run/probe-marker";
            };
          };
        };
      };

      testScript = ''
        machine.wait_for_unit("multi-user.target")

        with subtest("a service's timer triggers the service of the same name"):
            machine.wait_until_succeeds("test -e /run/probe-tick")
            machine.succeed("systemctl cat probe-tick.timer")

        with subtest("a sub-service's path unit triggers the service of the same name"):
            machine.succeed("systemctl is-active probe-child-marker.path")
            machine.succeed("touch /run/probe-trigger")
            machine.wait_until_succeeds("test -e /run/probe-marker")

        with subtest("a service knows the name of its unit"):
            machine.succeed("systemctl show probe-child.service --property=Environment --value | tr ' ' '\\n' | grep -qx UNIT=probe-child")
      '';
    };
  };
}
