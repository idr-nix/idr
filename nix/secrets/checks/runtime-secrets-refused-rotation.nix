# A deployment that changes a SOPS secret fails when a modular service that
# reloads for the secret refuses it, or one that restarts for it fails with
# it. Reloads and restarts that the secret's targets propagate could not fail
# it. One that changes only what is around the secret in its file leaves both
# services alone.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.runtime-secrets-refused-rotation = pkgs.testers.runNixOSTest {
      imports = [
        (lib.modules.importApply ./fixtures/runtime-secrets-fixture.nix {
          inherit top;
          # Generation switching is not supported by the nspawn test harness.
          useVM = true;
        })
      ];

      name = "runtime-secrets-refused-rotation";

      defaults = {pkgs, ...}: let
        token = {
          sopsFile = ../../testing/fixtures/runtime-secrets/initial.enc.json;
          format = "json";
          key = "api_token";
        };
        from = file: {
          reader.idr.secrets.token.sopsFile = lib.mkForce file;
          starter.idr.secrets.token.sopsFile = lib.mkForce file;
        };
      in {
        system.services.reader = {config, ...}: {
          idr.secrets.token = token;
          idr.secrets-reloads = [config.idr.secrets.token.reloadTarget];
          process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
          # It refuses every change.
          systemd.service.serviceConfig.ExecReload = "${pkgs.coreutils}/bin/false";
        };
        system.services.starter = {config, ...}: {
          idr.secrets.token = token;
          idr.secrets-restarts = [config.idr.secrets.token.restartTarget];
          process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
          # It starts once and fails every start after that, slowly enough
          # that a deployment which did not wait would be over before.
          systemd.service.serviceConfig.ExecStartPre = pkgs.writers.writeNu "start-once" ''
            if ("/run/starter-started" | path exists) {
              sleep 5sec
              exit 1
            }
            touch /run/starter-started
          '';
        };
        specialisation.updated.configuration.system.services = from ../../testing/fixtures/runtime-secrets/updated.enc.json;
        # The same token beside another value, for one more recipient.
        specialisation.reencrypted.configuration.system.services = from ../../testing/fixtures/runtime-secrets/reencrypted.enc.json;
      };

      testScript = ''
        machine.wait_for_unit("reader.service")
        machine.wait_for_unit("starter.service")
        system = machine.succeed("readlink -f /run/current-system").strip()

        def started():
            return machine.succeed("systemctl show starter.service -p InvocationID --value")

        first = started()
        machine.succeed(f"{system}/specialisation/reencrypted/bin/switch-to-configuration test", timeout=180)
        assert started() == first

        status, output = machine.execute(
            f"{system}/specialisation/updated/bin/switch-to-configuration test 2>&1",
            timeout=180,
        )
        print(output)
        assert status != 0, "the switch passed although the reader refused the secret"
        assert "reader.service" in output, output
        assert machine.succeed("systemctl show reader.service -p ReloadResult --value").strip() != "success"
        machine.succeed("systemctl is-active reader.service")
        # The switch restarted the starter itself and waited for it.
        assert "Failed to start starter.service" in output, output
      '';
    };
  };
}
