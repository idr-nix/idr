top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    # Mount paths are literal, even when they resemble systemd substitutions.
    keeperSuffix = " 100%";
  in {
    checks.systemd-modular-units = pkgs.testers.runNixOSTest {
      name = "systemd-modular-units";

      nodes.machine = let
        # A service that notes each start of its unit in its state directory.
        keeper = stateDirectory: dynamic: {
          process.argv = [
            "${pkgs.runtimeShell}"
            "-c"
            "IFS=:; for dir in $STATE_DIRECTORY; do echo $INVOCATION_ID >> $dir/started || exit 1; done; exec ${lib.getExe' pkgs.coreutils "sleep"} infinity"
          ];
          idr.stateDirectories =
            {default = stateDirectory;}
            // lib.optionalAttrs dynamic {
              archive = "/var/lib/private/keeper-archive";
            };
          # The restart path, which mesh workloads take, for one of them.
          systemd.service.stopIfChanged = !dynamic;
          systemd.service.serviceConfig = {
            DynamicUser = dynamic;
            StateDirectory = [(baseNameOf stateDirectory)] ++ lib.optional dynamic "keeper-archive";
            StateDirectoryMode = "0700";
          };
        };
        placed = suffix: {
          system.services.keeper.idr.dataDirs = {
            default.path = "/data/${suffix}${keeperSuffix}";
            archive = {
              path = "/archive/keeper";
              mount = "/archive";
            };
          };
          system.services.keeper-root.idr.dataDirs.default.path = "/data/${suffix}-root";
        };
      in {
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
        virtualisation.fileSystems."/archive" = {
          device = "tmpfs";
          fsType = "tmpfs";
        };
        system.services.keeper = keeper "/var/lib/private/keeper" true;
        system.services.keeper-root = keeper "/var/lib/keeper-root" false;
        specialisation.one.configuration = placed "one";
        specialisation.two.configuration = placed "two";
      };

      testScript = ''
        import shlex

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

        keepers = {"keeper": "/var/lib/private/keeper", "keeper-root": "/var/lib/keeper-root"}

        def invocation(unit):
            return machine.succeed(f"systemctl show {unit}.service --property=InvocationID --value").strip()

        def switch(place):
            """Deploys the configuration that places the keepers' data, as a
            deployment does, and checks that each keeper started again on
            the directory that it names."""
            before = {unit: invocation(unit) for unit in keepers}
            configuration = f"/run/booted-system/specialisation/{place}" if place else "/run/booted-system"
            machine.succeed(f"{configuration}/bin/switch-to-configuration test")
            for unit, state in keepers.items():
                machine.wait_for_unit(f"{unit}.service")
                started = invocation(unit)
                assert started != before[unit], f"{unit} did not restart"
                directory = state
                if place:
                    suffix = "-root" if unit == "keeper-root" else ${builtins.toJSON keeperSuffix}
                    data = f"/data/{place}{suffix}"
                    machine.succeed(f"test $(stat -c %U:%a {shlex.quote(data)}) = root:700")
                    directory = shlex.quote(f"{data}/data")
                    machine.succeed(f"findmnt --noheadings --mountpoint {state}")
                else:
                    machine.fail(f"findmnt --noheadings --mountpoint {state}")
                machine.succeed(f"grep -qx {started} {directory}/started")
                machine.succeed(f"test $(stat -c %a {directory}) = 700")

            archive = "/var/lib/private/keeper-archive"
            if place:
                machine.succeed(f"findmnt --mountpoint {archive}")
                archive = "/archive/keeper/data"
            else:
                machine.fail(f"findmnt --mountpoint {archive}")
            machine.succeed(f"grep -qx {invocation('keeper')} {archive}/started")

        with subtest("a data directory takes a running service's state"):
            for unit in keepers:
                machine.wait_for_unit(f"{unit}.service")
            switch("one")
            machine.succeed(f"test $(stat -c %U {shlex.quote(${builtins.toJSON "/data/one${keeperSuffix}/data"})}) != root")

        with subtest("a changed data directory restarts the service on the new one"):
            switch("two")
            machine.succeed("test $(wc -l < /archive/keeper/data/started) = 2")
            marker = shlex.quote(${builtins.toJSON "/data/one${keeperSuffix}/data/started"})
            machine.succeed(f"test $(wc -l < {marker}) = 1")

        with subtest("without a data directory, the service has its state directory again"):
            switch(None)
            machine.succeed("test $(wc -l < /var/lib/private/keeper/started) = 2")
      '';
    };
  };
}
