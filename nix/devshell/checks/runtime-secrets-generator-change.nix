top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.runtime-secrets-generator-change = pkgs.testers.runNixOSTest {
      imports = [
        (lib.modules.importApply ./runtime-secrets-fixture.nix {
          inherit top;
          useVM = true;
        })
      ];

      name = "runtime-secrets-generator-change";

      defaults = {
        config,
        pkgs,
        ...
      }: {
        idr.secrets-source = {
          auth-header = {
            secrets.TOKEN = config.idr.secrets.api-token;
            template = "Authorization: Bearer $TOKEN";
          };
          # Generated without inputs.
          salt.exec = "echo one";
          app-config = {
            secrets = {
              HEADER = config.idr.secrets.auth-header;
              SALT = config.idr.secrets.salt;
            };
            exec = ''
              ${pkgs.jq}/bin/jq -n '{authorization: env.HEADER, salt: env.SALT}'
            '';
          };
        };
        systemd.services.my-app = let
          secret = config.idr.secrets.app-config;
          app = pkgs.writers.writePython3 "my-app" {} ''
            import hashlib
            import pathlib
            import signal


            def reload_config(*_args):
                content = pathlib.Path("${secret.path}").read_bytes()
                temporary = pathlib.Path("/run/my-app/config.sha256.tmp")
                temporary.write_text(hashlib.sha256(content).hexdigest())
                temporary.replace("/run/my-app/config.sha256")


            signal.signal(signal.SIGHUP, reload_config)
            reload_config()
            while True:
                signal.pause()
          '';
        in {
          wantedBy = ["multi-user.target"];
          wants = [secret.reloadTarget];
          after = [secret.reloadTarget];
          partOf = [secret.reloadTarget];
          unitConfig.ReloadPropagatedFrom = [secret.reloadTarget];
          serviceConfig = {
            User = "my-app";
            Group = "my-app";
            SupplementaryGroups = [secret.group];
            RuntimeDirectory = "my-app";
            ExecStart = app;
            ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
          };
        };
        specialisation = let
          generator = {
            auth-header.template = lib.mkForce "X-API-Token: $TOKEN";
            app-config.exec = lib.mkForce ''
              ${pkgs.jq}/bin/jq -n '{authorization: env.HEADER, salt: env.SALT, version: 2}'
            '';
          };
        in {
          template-updated.configuration.idr.secrets-source.auth-header.template =
            lib.mkForce "X-API-Token: $TOKEN";
          generator-updated.configuration.idr.secrets-source = generator;
          root-updated.configuration.idr.secrets-source = generator // {salt.exec = lib.mkForce "echo two";};
        };
      };

      testScript = ''
        start_all()
        machine.wait_for_unit("my-app.service")
        machine.wait_until_succeeds("test -s /run/my-app/config.sha256")

        def application_state():
            token_hash, config_hash, application_hash, pid = machine.succeed(
                "set -e; "
                "sha256sum < /run/secrets/api-token; "
                "sha256sum < /run/idr-secrets/app-config; "
                "cat /run/my-app/config.sha256; printf '\\n'; "
                "systemctl show my-app -p MainPID --value"
            ).splitlines()
            return token_hash.split()[0], config_hash.split()[0], application_hash.strip(), pid.strip()

        template_system, generator_system, root_system = machine.succeed(
            "set -e; "
            "readlink -f /run/current-system/specialisation/template-updated; "
            "readlink -f /run/current-system/specialisation/generator-updated; "
            "readlink -f /run/current-system/specialisation/root-updated"
        ).splitlines()
        original_token_hash, original_config_hash, application_hash, original_pid = application_state()
        assert application_hash == original_config_hash
        assert original_pid != "0"

        with subtest("a template-only change reloads the application through the generated chain"):
            machine.succeed(template_system + "/bin/switch-to-configuration test", timeout=180)
            machine.wait_until_succeeds('test -z "$(systemctl list-jobs --no-legend)"')
            template_token_hash, template_hash, application_hash, application_pid = application_state()
            assert template_hash != original_config_hash
            assert template_token_hash == original_token_hash
            machine.wait_until_succeeds(
                "test \"$(cat /run/my-app/config.sha256)\" = " + template_hash, timeout=60
            )
            assert machine.succeed("systemctl show my-app -p MainPID --value").strip() == original_pid

        with subtest("a generator change reloads the application"):
            machine.succeed(generator_system + "/bin/switch-to-configuration test", timeout=180)
            machine.wait_until_succeeds('test -z "$(systemctl list-jobs --no-legend)"')
            generator_token_hash, generator_hash, application_hash, application_pid = application_state()
            assert generator_hash not in [original_config_hash, template_hash]
            assert generator_token_hash == original_token_hash
            machine.wait_until_succeeds(
                "test \"$(cat /run/my-app/config.sha256)\" = " + generator_hash, timeout=60
            )
            assert machine.succeed("systemctl show my-app -p MainPID --value").strip() == original_pid

        with subtest("a change of a generated secret without inputs reloads the application"):
            machine.succeed(root_system + "/bin/switch-to-configuration test", timeout=180)
            machine.wait_until_succeeds('test -z "$(systemctl list-jobs --no-legend)"')
            root_token_hash, root_hash, application_hash, application_pid = application_state()
            assert root_hash != generator_hash
            machine.wait_until_succeeds(
                "test \"$(cat /run/my-app/config.sha256)\" = " + root_hash, timeout=60
            )
            assert machine.succeed("systemctl show my-app -p MainPID --value").strip() == original_pid
      '';
    };
  };
}
