top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guest = pkgs.pkgsLinux;
    id = "777777777777";
    test = lib.getExe' guest.coreutils "test";
    app = guest.writers.writeHaskellBin "voice" {libraries = [guest.haskellPackages.unix];} (builtins.readFile ./rolling-window.hs);
  in {
    checks.mesh-rolling-window = pkgs.testers.runNixOSTest ({meshFixture, ...}: {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "mesh-rolling-window";
      defaults = {
        system.services.voice = {config, ...}: {
          imports = [
            (meshFixture.mkService {
              inherit id;
              peers = [id];
              body = "voice";
            })
          ];
          idr.secrets.marker.template = "one";
          idr.secrets-restarts = [config.idr.secrets.marker.restartTarget];
          systemd.service.serviceConfig.LoadCredential = ["marker:${config.idr.secrets.marker.path}"];
          idr.mesh = {
            rolling = {
              enable = true;
              # Longer than the drain window. A quick exit must still
              # require successful startup and verification.
              drainSeconds = 5;
              admissionTimeoutSeconds = 30;
              restartCheck = [test "!" "-e" "/run/refuse-restart"];
            };
            healthChecks.serving = {
              exec = [test "!" "-e" "/run/unhealthy"];
              intervalSeconds = 1;
              successThreshold = 1;
              failureThreshold = 1;
            };
          };
          systemd.service.wantedBy = lib.mkForce ["multi-user.target"];
          process.argv = lib.mkForce ["${app}/bin/voice"];
        };
        systemd.services.voice.environment.REVISION = lib.mkDefault "original";
      };
      nodes.alpha = {
        system.services.voice.idr.mesh.rolling.wait = 4;
        idr.mesh.verificationTimeoutSeconds = 10;
        specialisation = {
          long.configuration.systemd.services.voice = {
            environment.REVISION = "long";
            serviceConfig.ExecStartPost = ["${guest.coreutils}/bin/sleep 6"];
          };
          second.configuration.systemd.services.voice.environment.REVISION = "second";
          third.configuration.systemd.services.voice.environment.REVISION = "third";
        };
      };
      testScript =
        meshFixture.script
        + ''
          setup_mesh()
          for machine in members.values():
              machine.wait_for_unit("voice.service")
              wait_registered(machine, "voice")
          alpha.wait_until_succeeds(inside("jq -e 'any(.members[]; .state == \"ready\")' /run/idr-mesh/peers/${id}.json", "voice"))

          def value(field):
              return alpha.succeed(f"systemctl show voice -P {field}").strip()

          def current(version):
              alpha.wait_until_succeeds("idr-mesh status | jq -e '.workloads.voice.rollout.current'", timeout=30)
              alpha.wait_until_succeeds(f"test -z \"$({admin} get {scope}${id}/turns/restart --prefix --print-value-only)\"", timeout=20)
              alpha.succeed(f"grep -zFxq REVISION={version} /proc/$(systemctl show voice -P MainPID)/environ")

          def deploy(tag, spec):
              alpha.succeed(f"systemd-run --unit={tag} --property=Type=oneshot --remain-after-exit --no-block "
                            f"/run/booted-system/specialisation/{spec}/bin/switch-to-configuration test")

          def complete(tag, limit=20):
              alpha.wait_for_unit(tag+".service", timeout=limit)

          current("original")
          with subtest("a fast drain waits for slow startup and fresh health"):
              old = value("InvocationID")
              deploy("quick", "long")
              alpha.wait_until_succeeds("test $(systemctl show voice -P SubState) = start-post", timeout=24)
              assert value("InvocationID") != old
              alpha.succeed("touch /run/unhealthy")
              alpha.wait_for_unit("voice.service", timeout=12)
              alpha.wait_until_succeeds("jq -e '.checks.serving == \"fail\"' /run/idr-mesh-readiness/voice/status.json", timeout=5)
              alpha.succeed("test $(systemctl show quick -P ActiveState) = activating")
              alpha.succeed("rm /run/unhealthy")
              complete("quick")
              current("long")

          def slow(tag, rollback):
              old = value("InvocationID")
              pid = value("MainPID")
              deploy(tag, "second")
              alpha.wait_until_succeeds("test $(systemctl show voice -P SubState) = stop-sigterm", timeout=20)
              job = value("Job")
              assert job
              complete(tag, 12)
              assert value("SubState") == "stop-sigterm"
              done = int(alpha.succeed(f"systemctl show {tag} -P ActiveEnterTimestampMonotonic"))
              assert done - int(value("ActiveExitTimestampMonotonic")) >= 4_000_000
              for spec in (["third", "long"] if rollback else ["third"]):
                  deploy(tag+spec, spec)
                  complete(tag+spec, 12)
                  assert value("InvocationID") == old and value("Job") == job
                  assert value("SubState") == "stop-sigterm"
              alpha.succeed(f"kill -USR1 {pid}")
              alpha.wait_until_succeeds(f"test $(systemctl show voice -P InvocationID) != {old} && systemctl is-active voice", timeout=30)
              current("long" if rollback else "third")

          with subtest("a switch and rollback finish during the same shutdown"):
              slow("slow", True)
          with subtest("the process that starts after a long drain uses the latest version"):
              slow("latest", False)
          with subtest("a refused restart fails the switch and preserves the old process"):
              old = value("InvocationID")
              alpha.succeed("touch /run/refuse-restart")
              deploy("veto", "second")
              alpha.wait_until_succeeds("systemctl is-failed veto", timeout=20)
              assert value("InvocationID") == old
              alpha.succeed("rm /run/refuse-restart", "systemctl reset-failed")
              deploy("retry", "second")
              complete("retry")
              current("second")
          with subtest("rolling back while waiting for admission preserves the original process"):
              old = value("InvocationID")
              beta.succeed("idr-mesh turn acquire voice hold")
              deploy("blocked", "third")
              complete("blocked")
              assert value("Job") and value("InvocationID") == old
              deploy("revert", "second")
              complete("revert")
              alpha.wait_until_succeeds("test -z \"$(systemctl show voice -P Job)\"", timeout=12)
              beta.succeed("idr-mesh turn release voice hold")
              current("second")
              assert value("InvocationID") == old
          with subtest("a fast restart of an unready member can recover after the switch"):
              old = value("InvocationID")
              alpha.succeed("touch /run/unhealthy")
              alpha.wait_until_succeeds("jq -e '.checks.serving == \"fail\"' /run/idr-mesh-readiness/voice/status.json")
              deploy("recover", "third")
              complete("recover")
              assert value("InvocationID") != old and value("ActiveState") == "active"
              alpha.wait_until_succeeds("jq -e '.checks.serving == \"fail\"' /run/idr-mesh-readiness/voice/status.json")
              alpha.succeed("rm /run/unhealthy")
              current("third")
          with subtest("a fast restart of a healthy member fails verification without killing the replacement"):
              old = value("InvocationID")
              deploy("bad-health", "second")
              alpha.wait_until_succeeds(f"jq -e '.invocation == \"{old}\" and .phase == \"draining\"' /run/idr-mesh-roll/voice/result.json", timeout=20)
              alpha.succeed("touch /run/unhealthy")
              alpha.wait_until_succeeds("systemctl is-failed bad-health", timeout=35)
              replacement = value("InvocationID")
              assert replacement != old and value("ActiveState") == "active"
              alpha.succeed("rm /run/unhealthy", "systemctl reset-failed")
              current("second")
              assert value("InvocationID") == replacement
        '';
    });
  };
}
