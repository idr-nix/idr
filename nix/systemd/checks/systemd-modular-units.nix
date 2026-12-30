top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    # Mount paths are literal, even when they resemble systemd substitutions.
    keeperSuffix = " 100%";
    sample = name: dependency: {
      process.argv = ["/bin/true"];
      idr.mountProviders."/srv/${name}" = {};
      idr.dataDirs.default = {
        path = "/srv/${dependency}/state";
        requiredMount = "/srv/${dependency}";
      };
      idr.stateDirectories.default = "/var/lib/${name}";
      systemd.service.serviceConfig.StateDirectory = name;
    };
    invalid =
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
        modules = [
          top.self.modules.nixos.systemd
          top.self.modules.nixos.sops
          top.self.modules.nixos.secrets
          {
            system.stateVersion = "26.11";
            systemd.services."volume@".serviceConfig.ExecStart = "/bin/true";
            systemd.services.off.enable = false;
            systemd.services.nested.serviceConfig.ExecStart = "/bin/true";
            idr.mountProviders = {
              "/srv/disk".unit = "volume@disk.service";
              "/srv/off".unit = "off.service";
              "/srv/off/child".unit = "nested.service";
            };
            systemd.mounts = [
              {
                enable = false;
                where = "/srv/masked";
                what = "tmpfs";
                type = "tmpfs";
              }
            ];
            system.services = {
              a = sample "a" "b";
              b = sample "b" "a";
              missing = sample "missing" "masked";
              disabled = sample "disabled" "off";
              template = sample "template" "disk";
              outside = lib.mkMerge [(sample "outside" "outside-pool") {idr.dataDirs.default.allowExternalMount = true;}];
            };
          }
        ];
      }).config;
    errors = map (a: a.message) (lib.filter (a: !a.assertion) invalid.assertions);
    has = fragment: lib.any (lib.hasInfix fragment) errors;
    presetMachine =
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
        modules =
          (with top.self.modules.nixos; [systemd sops secrets mesh])
          ++ [
            {
              idr.systemd.preset.enable = true;
              systemd.services.parent.serviceConfig.UMask = "0027";
              system.services.parent = {config, ...}: {
                process.argv = ["/bin/true"];
                idr.preset.enable = false;
                services.child.process.argv = ["/bin/true"];
                services.child.systemd.service.serviceConfig = {
                  inherit (config.systemd.unit.serviceConfig) UMask;
                  Type = "oneshot";
                };
              };
            }
          ];
      }).config;
    defaults = presetMachine.systemd.services;
    filter = presetMachine.system.services.parent.idr.preset.systemCallFilter;
    checked = assert !(defaults.parent.serviceConfig.DynamicUser or false);
    assert !(defaults.parent.serviceConfig ? SystemCallFilter);
    assert defaults.parent-child.serviceConfig.SystemCallFilter == filter;
    assert defaults.parent-child.serviceConfig.DynamicUser;
    assert defaults.parent-child.serviceConfig.UMask == "0027";
    assert defaults.parent.serviceConfig.Restart == "always";
    assert defaults.parent-child.serviceConfig.Restart == "no";
    assert has "dependency cycle involving a";
    assert has "no declared mount at /srv/masked";
    assert has "Mount provider off.service for disabled";
    assert has "Mount provider off.service for nested";
    assert !(has "volume@disk.service for template" || has "no declared mount at /srv/outside-pool");
      pkgs.testers.runNixOSTest;
  in {
    checks.systemd-modular-units = checked {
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
              requiredMount = "/archive";
            };
          };
          system.services.keeper-root.idr.dataDirs.default.path = "/data/${suffix}-root";
        };
      in {
        imports = with top.self.modules.nixos; [sops secrets systemd mesh];
        system.services.backend = {
          process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
          idr.mountProviders."/srv/volume".unit = "attach";
          systemd.services.attach = {
            unitConfig.StopWhenUnneeded = true;
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = [
                "${pkgs.coreutils}/bin/test -f /run/provide"
                "${pkgs.util-linux}/bin/mount --mkdir --bind /var/lib/volume /srv/volume"
              ];
              ExecStop = "${pkgs.util-linux}/bin/umount /srv/volume";
              Restart = "on-failure";
              RestartSec = "100ms";
            };
            unitConfig.StartLimitIntervalSec = 0;
          };
        };
        systemd.tmpfiles.rules = [
          "d /var/lib/volume 0700 root root -"
          "d /var/lib/child 0700 root root -"
        ];
        idr.mountProviders."/srv/volume/child".unit = "child@data.service";
        idr.systemd.requiredPaths.identity = ["/srv/volume/child/identity 100%" "/archive/name"];
        systemd.services.identity = {
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${pkgs.coreutils}/bin/touch '/srv/volume/child/identity 100%%'";
          };
        };
        systemd.services."child@" = {
          unitConfig.StopWhenUnneeded = true;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${pkgs.util-linux}/bin/mount --mkdir --bind /var/lib/child /srv/volume/child";
            ExecStop = "${pkgs.util-linux}/bin/umount /srv/volume/child";
          };
        };
        system.services.attached = lib.mkMerge [
          (keeper "/var/lib/private/attached" true)
          {
            idr.dataDirs.default.path = "/srv/volume/child/state";
            systemd.service.wantedBy = lib.mkForce [];
          }
        ];
        system.services.probe = {
          idr.preset.enable = lib.mkDefault true;
          idr.slice.settings.MemoryMax = lib.mkDefault "128M";
          idr.preset.units.tick.enable = false;
          systemd.services.reader = {
            wantedBy = ["multi-user.target"];
            restartIfChanged = false;
            serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
          };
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
        system.services.shared-test = {
          idr.preset.enable = true;
          process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
          idr.slice.name = "system-probe";
          idr.slice.settings.MemoryMax = "256M";
        };
        virtualisation.fileSystems."/archive" = {
          device = "tmpfs";
          fsType = "tmpfs";
        };
        system.services.keeper = keeper "/var/lib/private/keeper" true;
        system.services.keeper-root = keeper "/var/lib/keeper-root" false;
        specialisation.one.configuration = {
          imports = [(placed "one")];
          system.services.probe.idr.slice.name = "system-new";
        };
        specialisation.two.configuration = {
          imports = [(placed "two")];
          system.services.probe.idr.preset.enable = false;
        };
      };

      testScript = ''
        import shlex

        machine.wait_for_unit("multi-user.target")


        def invocation(unit):
            return machine.succeed(f"systemctl show {unit}.service --property=InvocationID --value").strip()

        def prop(unit, key):
            return machine.succeed(f"systemctl show {unit} -p {key} --value").strip()

        with subtest("the preset isolates helpers and groups services in nested and shared slices"):
            for unit in ["probe", "probe-reader", "shared-test", "probe-child"]:
                machine.wait_for_unit(unit + ".service")
            assert prop("probe-reader.service", "Slice") == "system-probe.slice"
            assert prop("probe-child.service", "Slice") == "system-probe-child.slice"
            assert prop("probe-child.service", "DynamicUser") == "no"
            assert prop("shared-test.service", "Slice") == "system-probe.slice"
            assert prop("system-probe.slice", "MemoryMax") == str(256 * 1024**2)
            assert prop("probe.service", "User") != prop("probe-reader.service", "User")
            pid = prop("probe.service", "MainPID")
            machine.succeed(f"grep -q '^CapBnd:.*0000000000000000' /proc/{pid}/status")
            machine.succeed("touch /dev/shm/host")
            machine.fail(f"test -e /proc/{pid}/root/dev/shm/host")

        with subtest("a storage provider can recover without a deployment"):
            machine.fail("systemctl start attached.service")
            machine.fail("test -e /srv/volume/child")
            machine.succeed("touch /run/provide")
            machine.wait_until_succeeds("systemctl is-active attached.service", timeout=30)
            first = invocation("attached")
            machine.succeed("systemctl restart backend-attach.service")
            machine.wait_until_succeeds("systemctl is-active attached.service", timeout=30)
            assert first != invocation("attached")
            machine.succeed("test $(wc -l < /var/lib/child/state/data/started) = 2")
            machine.succeed("systemctl stop attached.service")
            machine.wait_until_fails("mountpoint /srv/volume", timeout=20)

        with subtest("a required file pulls in its nested providers before creation"):
            machine.succeed("systemctl start identity.service")
            machine.succeed("test -f '/var/lib/child/identity 100%'")
            assert "archive.mount" in prop("identity.service", "Requires").split()
            machine.wait_until_fails("mountpoint /srv/volume", timeout=20)

        with subtest("a deliberate stop cancels an outstanding storage request"):
            machine.succeed("rm /run/provide")
            machine.fail("systemctl start attached.service")
            machine.succeed("systemctl stop attached.service")
            machine.wait_until_succeeds("systemctl show backend-attach -p SubState --value | grep -x dead", timeout=15)
            machine.succeed("touch /run/provide", "systemctl start backend-attach.service")
            machine.wait_until_fails("systemctl is-active backend-attach.service", timeout=20)
            machine.fail("systemctl is-active attached.service")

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
            before = invocation("probe")
            switch("one")
            machine.wait_for_unit("probe.service")
            assert before != invocation("probe")
            assert prop("probe.service", "Slice") == "system-new.slice"
            assert "/system-new.slice/" in prop("probe-reader.service", "ControlGroup")
            machine.succeed(f"test $(stat -c %U {shlex.quote(${builtins.toJSON "/data/one${keeperSuffix}/data"})}) != root")

        with subtest("a changed data directory restarts the service on the new one"):
            switch("two")
            machine.wait_for_unit("probe.service")
            assert prop("probe.service", "Slice") == "system.slice"
            assert prop("probe-child.service", "Slice") == "system.slice"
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
