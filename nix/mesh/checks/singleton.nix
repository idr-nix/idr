# Releasing a singleton lease early requires all the host units' cleanup
# to have completed as well as the packet gates to have closed.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    id = "888888888888";
    familiesValid = addresses: let
      cfg =
        (top.inputs.nixpkgs.lib.nixosSystem {
          inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
          modules = [
            {
              imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh secrets sops systemd;};
              system.services.owner = {
                imports = [top.self.modules.service.mesh];
                idr.mesh = {
                  inherit id;
                  singleton = {
                    enable = true;
                    outerPeers = ["192.0.2.9" "2001:db8::9"];
                    outerAddresses = addresses;
                  };
                };
                process.argv = ["/bin/true"];
              };
            }
          ];
        }).config.system.services.owner;
    in
      lib.all (a: a.assertion) cfg.assertions;
  in {
    checks.mesh-singleton = assert lib.assertMsg (familiesValid [] && familiesValid ["192.0.2.1" "2001:db8::1"] && !(familiesValid ["192.0.2.1"]) && !(familiesValid ["2001:db8::1"])) "A singleton must fence every declared outer peer family.";
      pkgs.testers.runNixOSTest ({meshFixture, ...}: {
        name = "mesh-singleton";
        imports = [
          (lib.modules.importApply ./fixture.nix {
            inherit top;
            leaseTTLSeconds = 15;
          })
        ];
        nodes.alpha = {
          system.services.owner = {
            imports = [top.self.modules.service.mesh];
            idr.network.units = ["helper"];
            systemd.services.helper.serviceConfig.ExecStart = "${lib.getExe' pkgs.pkgsLinux.coreutils "sleep"} infinity";
            idr.mesh = {
              inherit id;
              singleton = {
                enable = true;
                units = ["host-resource"];
                # Readiness from health checks includes the start of the unit.
                healthTimeoutSeconds = 20;
              };
              # The election follows the workload's own health check.
              healthChecks.election = {
                exec = [(lib.getExe' pkgs.pkgsLinux.coreutils "test") "-e" "/run/ready-for-election"];
                intervalSeconds = 1;
                successThreshold = 1;
                failureThreshold = 1;
              };
            };
            process.argv = [(lib.getExe' pkgs.pkgsLinux.coreutils "sleep") "infinity"];
          };
          system.services.joined = {
            idr.network.join = "owner";
            idr.network.units = ["job@"];
            process.argv = [(lib.getExe' pkgs.pkgsLinux.coreutils "sleep") "infinity"];
            systemd.service.requires = ["joined-job.socket"];
            systemd.sockets.job = {
              partOf = ["joined.service"];
              socketConfig = {
                ListenStream = "/run/joined-job.sock";
                Accept = true;
              };
            };
            systemd.services."job@".serviceConfig = {
              StandardInput = "socket";
              Restart = "no";
              ExecStart = "${lib.getExe' pkgs.pkgsLinux.coreutils "sleep"} infinity";
              ExecStop = "${lib.getExe' pkgs.pkgsLinux.coreutils "cat"} /run/finish-job-stop";
            };
          };
          specialisation.rules.configuration.system.services.owner.idr.mesh.firewall.input = "tcp dport 9100 accept";
          systemd.tmpfiles.rules = ["f /run/ready-for-election 0644 root root -"];
          systemd.services.host-resource.serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = lib.getExe' pkgs.pkgsLinux.coreutils "true";
            ExecStop = pkgs.writeShellScript "release-host-resource" ''
              set -eu
              # A cleanup hook can itself need netd's lock for this workload.
              /etc/idr-mesh/bin/idr-mesh ctl ensure owner
              ${lib.getExe' pkgs.pkgsLinux.coreutils "touch"} /run/releasing-host-resource
              while ! test -e /run/finish-host-stop; do
                ${lib.getExe' pkgs.pkgsLinux.coreutils "sleep"} 0.05
              done
              test ! -e /run/fail-host-stop
            '';
          };
        };
        testScript =
          meshFixture.script
          + ''
            import signal
            import time

            alpha.start()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            key = scope + "${id}/singleton"

            def lease(*, acquiring=False):
                command = admin + f"get {key} --write-out=json"
                result = json.loads(alpha.wait_until_succeeds(command, timeout=15) if acquiring else alpha.succeed(command))
                return next((kv["lease"] for kv in result.get("kvs", [])), None)

            def owner():
                alpha.wait_until_succeeds(
                    "systemctl is-active --quiet idr-mesh-active@owner.target && "
                    "systemctl is-active --quiet host-resource.service && test -e /run/idr-mesh-apply/owner/active"
                )
                held = lease(acquiring=True)
                alpha.wait_for_unit("owner.service")
                alpha.wait_for_unit("owner-helper.service")
                shared = "mountpoint /run/idr-mesh/shared"
                alpha.succeed(inside(shared, "owner"))
                alpha.fail(inside(shared, "owner-helper"))
                # The readiness launcher must pass systemd's ignored SIGPIPE to sleep.
                status = alpha.succeed("grep '^SigIgn:' /proc/$(systemctl show owner -P MainPID)/status")
                assert int(status.split()[1], 16) & (1 << (signal.SIGPIPE - 1)), status
                assert held is not None
                metrics = alpha.succeed("idr-mesh metrics /run/mesh-test.prom && cat /run/mesh-test.prom")
                assert 'idr_mesh_workload_singleton{workload="owner",service="${id}"} 1' in metrics, metrics
                return held

            def yielding():
                alpha.succeed("rm /run/ready-for-election")
                alpha.wait_until_fails("systemctl is-active --quiet owner-helper.service")
                alpha.wait_until_succeeds(
                    "test -e /run/releasing-host-resource && "
                    "jq -e '.state.deadline == null' /run/idr-mesh-apply/owner/singleton.json && "
                    "test ! -e /run/idr-mesh-apply/owner/active"
                )

            with subtest("a deactivating host unit keeps the lease until its clean stop"):
                held = owner()
                yielding()
                assert lease() == held, "released the lease while the host stop was pending"
                alpha.succeed("touch /run/finish-host-stop")
                retry(lambda _: lease() != held, timeout_seconds=5)
                alpha.succeed("test \"$(systemctl show -p ActiveState --value host-resource)\" = inactive")

            with subtest("a socket-activated instance in a joined service also holds the lease"):
                alpha.succeed("rm /run/releasing-host-resource", "touch /run/ready-for-election")
                held = owner()
                alpha.wait_for_unit("joined-job.socket")
                jobs = "systemctl show 'joined-job@*.service' -P "
                assert not alpha.succeed(jobs + "MainPID").strip()
                alpha.succeed("mkfifo /run/finish-job-stop", "${lib.getExe pkgs.pkgsLinux.socat} -u /dev/null UNIX-CONNECT:/run/joined-job.sock")
                alpha.wait_until_succeeds(jobs + "ActiveState | grep -Fx active")
                pid = alpha.succeed(jobs + "MainPID").strip()
                alpha.succeed(f"test /proc/{pid}/ns/net -ef /run/idr-mesh-netns/owner/namespace")
                yielding()
                alpha.wait_until_succeeds("systemctl show host-resource -P ActiveState | grep -Fx inactive")
                assert alpha.succeed(jobs + "ActiveState").strip() == "deactivating"
                assert lease() == held, "released the lease while the job stop was pending"
                alpha.succeed(": > /run/finish-job-stop")
                retry(lambda _: lease() != held, timeout_seconds=5)

            with subtest("a failed stop leaves the previous lease to expire"):
                alpha.succeed("rm /run/releasing-host-resource", "touch /run/ready-for-election /run/fail-host-stop")
                held = owner()
                yielding()
                alpha.wait_until_succeeds("systemctl is-failed host-resource.service")
                # Past netd's bounded wait, within the renewed 15 s lease.
                alpha.succeed("sleep 3")
                assert lease() == held, "revoked the lease after failed host cleanup"
                retry(lambda _: lease() != held, timeout_seconds=20)

            with subtest("a candidate whose namespace fails to come up for a while still takes over"):
                alpha.succeed("rm /run/fail-host-stop")
                # The candidate takes over once the lease has expired. That
                # needs the namespace, so it cancels a stop still under way.
                alpha.wait_until_succeeds("systemctl stop idr-mesh-netns@owner.service")
                # The table of the permits outlives the units. After a boot the
                # namespace has none until its firewall runs.
                alpha.succeed("ip netns exec idr-mesh-owner nft delete table inet idr_singleton")
                # netd cannot create the directory of its keys.
                alpha.succeed("touch /run/ready-for-election", "chattr +i /run/idr-mesh-keys")
                # More starts than systemd's default limit allows within 10 s
                # end neither the retries nor the pause of 5 s between them.
                for _ in range(6):
                    alpha.fail("systemctl start idr-mesh-netns@owner.service")
                restarts = "systemctl show idr-mesh-netns@owner.service -P NRestarts"
                seen = int(alpha.succeed(restarts))
                began = time.monotonic()
                alpha.wait_until_succeeds(f"test $({restarts}) -ge {seen + 2}", timeout=60)
                assert time.monotonic() - began > 5, "retried the namespace without a pause"
                alpha.succeed("chattr -i /run/idr-mesh-keys")
                owner()

            with subtest("a change of the firewall leaves the fence with its permit in place"):
                # A table that is replaced gets another handle.
                fence = "ip netns exec idr-mesh-owner nft -j list tables | jq -e '.nftables[].table | select(.name? == \"idr_singleton\") | .handle'"
                before = alpha.succeed(fence)
                alpha.succeed("/run/current-system/specialisation/rules/bin/switch-to-configuration test")
                alpha.succeed("ip netns exec idr-mesh-owner nft list table inet idr_mesh_firewall | grep 9100")
                assert alpha.succeed(fence) == before
          '';
      });
  };
}
