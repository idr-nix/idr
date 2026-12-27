top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    quoted = "  it's \"double\" \\ \\\" \$HOME \${HOME} `id`\ttab \\\nnext\nINJECTED=1\nlast's line  ";
  in {
    checks.systemd-secret-environment = pkgs.testers.runNixOSTest {
      imports = [
        (lib.modules.importApply ../../secrets/checks/fixtures/runtime-secrets-fixture.nix {
          inherit top;
          # Generation switching is not supported by the nspawn test harness.
          useVM = true;
        })
      ];

      name = "systemd-secret-environment";

      defaults = {
        config,
        pkgs,
        ...
      }: {
        idr.secrets.quoted.exec = "printf '%s\\n\\n' ${lib.escapeShellArg quoted}";
        idr.systemd.services.my-app.environment = {
          API_URL = "https://example.com";
          API_TOKEN = config.idr.secrets.api-token;
          QUOTED = config.idr.secrets.quoted;
          WORKERS = 4;
          DEBUG = false;
        };
        systemd.services.my-app = {
          wantedBy = ["multi-user.target"];
          serviceConfig = {
            User = "my-app";
            Group = "my-app";
            RuntimeDirectory = "my-app";
            ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
          };
          path = [pkgs.coreutils];
          script = ''
            printf '%s' "$API_TOKEN" | sha256sum > /run/my-app/token.sha256
            printf '%s' "$QUOTED" | sha256sum > /run/my-app/quoted.sha256
            printf '%s\n' "$API_URL" "$WORKERS" "$DEBUG" > /run/my-app/settings
            exec env --ignore-signal=HUP sleep infinity
          '';
        };
        specialisation.updated.configuration.idr.secrets.api-token.sopsFile =
          lib.mkForce ../../testing/fixtures/runtime-secrets/updated.enc.json;
      };

      testScript = ''
        start_all()
        machine.wait_for_unit("my-app.service")
        machine.wait_until_succeeds("test -s /run/my-app/settings")

        def token_hash():
            return machine.succeed(
                "bash -ec 'value=$(cat /run/secrets/api-token); "
                "printf %s \"$value\" | sha256sum'"
            ).split()[0]

        with subtest("provide typed settings and trim trailing newlines from the secret"):
            assert machine.succeed("cat /run/my-app/settings").splitlines() == [
                "https://example.com", "4", "false",
            ]
            original_hash = token_hash()
            assert machine.succeed("cat /run/my-app/token.sha256").split()[0] == original_hash
            environment = machine.succeed("systemctl show my-app -p Environment --value")
            assert "API_TOKEN=" not in environment
            original_pid = machine.succeed("systemctl show my-app -p MainPID --value").strip()
            assert original_pid != "0"

        with subtest("preserve quotes, escapes, expansions and inner newlines of a secret"):
            quoted_hash = machine.succeed("cat /run/my-app/quoted.sha256").split()[0]
            assert quoted_hash == "${builtins.hashString "sha256" quoted}"

        with subtest("an unchanged deployment reruns the generator without restarting the service"):
            invocation = "systemctl show idr-secrets -p InvocationID --value"
            before = machine.succeed(invocation).strip()
            machine.succeed("/run/current-system/bin/switch-to-configuration test")
            assert machine.succeed(invocation).strip() != before
            assert machine.succeed("systemctl show my-app -p MainPID --value").strip() == original_pid

        with subtest("a service with a signal-only reload command restarts to receive a changed secret"):
            machine.succeed(
                "/run/current-system/specialisation/updated/bin/switch-to-configuration test",
                timeout=180,
            )
            machine.wait_for_unit("my-app.service")
            updated_hash = token_hash()
            assert updated_hash != original_hash
            machine.wait_until_succeeds(
                "test \"$(cut -d ' ' -f 1 /run/my-app/token.sha256)\" = " + updated_hash
            )
            updated_pid = machine.succeed("systemctl show my-app -p MainPID --value").strip()
            assert updated_pid != "0" and updated_pid != original_pid

        with subtest("a failed generation cannot start the service with its previous environment"):
            machine.succeed("systemctl stop my-app idr-secrets", "rm /run/secrets/api-token")
            machine.fail("systemctl start my-app")
            machine.succeed("systemctl is-failed idr-secrets", "test -s /run/idr-secrets/my-app-env")
            machine.fail("test -e /run/my-app/token.sha256")
      '';
    };
  };
}
