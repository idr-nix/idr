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
            alpha.start()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            key = scope + "${id}/singleton"

            def lease():
                result = json.loads(alpha.succeed(admin + f"get {key} --write-out=json"))
                return next((kv["lease"] for kv in result.get("kvs", [])), None)

            def owner():
                alpha.wait_until_succeeds(
                    "systemctl is-active --quiet idr-mesh-active@owner.target && "
                    "systemctl is-active --quiet host-resource.service && test -e /run/idr-mesh-apply/owner/active"
                )
                held = lease()
                alpha.wait_for_unit("owner.service")
                alpha.wait_for_unit("owner-helper.service")
                shared = "mountpoint /run/idr-mesh/shared"
                alpha.succeed(inside(shared, "owner"))
                alpha.fail(inside(shared, "owner-helper"))
                assert held is not None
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

            with subtest("a failed stop leaves the previous lease to expire"):
                alpha.succeed("rm /run/releasing-host-resource", "touch /run/ready-for-election /run/fail-host-stop")
                held = owner()
                yielding()
                alpha.wait_until_succeeds("systemctl is-failed host-resource.service")
                # Past netd's bounded wait, within the renewed 15 s lease.
                alpha.succeed("sleep 3")
                assert lease() == held, "revoked the lease after failed host cleanup"
                retry(lambda _: lease() != held, timeout_seconds=20)
          '';
      });
  };
}
