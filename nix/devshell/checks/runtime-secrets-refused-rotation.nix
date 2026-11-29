# A deployment that changes a SOPS secret fails when a modular service that
# reloads for the secret refuses it. Reloads that the secret's targets
# propagate could not fail it.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.runtime-secrets-refused-rotation = pkgs.testers.runNixOSTest {
      imports = [
        (lib.modules.importApply ./runtime-secrets-fixture.nix {
          inherit top;
          # Generation switching is not supported by the nspawn test harness.
          useVM = true;
        })
      ];

      name = "runtime-secrets-refused-rotation";

      defaults = {pkgs, ...}: {
        system.services.reader = {config, ...}: {
          idr.secrets-source.token = {
            sopsFile = ./fixtures/runtime-secrets/initial.enc.json;
            format = "json";
            key = "api_token";
          };
          idr.secrets-reloads = [config.idr.secrets.token.reloadTarget];
          process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
          # It refuses every change.
          systemd.service.serviceConfig.ExecReload = "${pkgs.coreutils}/bin/false";
        };
        specialisation.updated.configuration.system.services.reader.idr.secrets-source.token.sopsFile =
          lib.mkForce ./fixtures/runtime-secrets/updated.enc.json;
      };

      testScript = ''
        machine.wait_for_unit("reader.service")
        status, output = machine.execute(
            "/run/current-system/specialisation/updated/bin/switch-to-configuration test 2>&1",
            timeout=180,
        )
        print(output)
        assert status != 0, "the switch passed although the reader refused the secret"
        assert "reader.service" in output, output
        assert machine.succeed("systemctl show reader.service -p ReloadResult --value").strip() != "success"
        machine.succeed("systemctl is-active reader.service")
      '';
    };
  };
}
