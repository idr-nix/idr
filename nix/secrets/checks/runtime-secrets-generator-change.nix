top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.runtime-secrets-generator-change = pkgs.testers.runNixOSTest {
      imports = [
        (lib.modules.importApply ./fixtures/runtime-secrets-fixture.nix {
          inherit top;
          useVM = true;
        })
      ];

      name = "runtime-secrets-generator-change";

      defaults = machine @ {
        config,
        pkgs,
        ...
      }: {
        idr.secrets = {
          api-token.generate.password = {};
          auth-header = {
            secrets.TOKEN = config.idr.secrets.api-token;
            template = "Authorization: Bearer $TOKEN";
          };
          previous-header.previousOf = {
            secrets.TOKEN = config.idr.secrets.api-token;
            template = "Bearer $TOKEN";
          };
          # Generated without inputs.
          salt.exec = "echo one";
          app-config = {
            secrets = {
              HEADER = config.idr.secrets.auth-header;
              SALT = config.idr.secrets.salt;
              PREVIOUS = config.system.services.holder.idr.secrets.previous;
            };
            exec = pkgs.writers.writeNu "generate-app-config" ''
              if ("/run/refuse-once" | path exists) {
                mv /run/refuse-once /run/refused
                exit 1
              }
              {authorization: $env.HEADER, salt: $env.SALT, previous: $env.PREVIOUS} | to json
            '';
          };
          # Another machine can provide the same source under its own
          # name, with an independent lifetime and a local input.
          copy = removeAttrs (top.idr-lib.secretSourceOf config.system.services.holder.idr.secrets.previous) ["retainFor"];
        };
        # Fail after queuing a restart of the generator but before arming
        # the next deadline. Both jobs must still be able to finish.
        systemd.services.idr-secrets-notify.serviceConfig.ExecStartPost =
          lib.mkBefore ["${pkgs.coreutils}/bin/test ! -f /run/refuse-notifier"];
        system.services.holder = {config, ...}: let
          secret = config.idr.secrets.previous;
        in {
          idr.secrets.previous = {
            previousOf = machine.config.idr.secrets.api-token;
            retainFor = 3600;
          };
          idr.secrets-restarts = [secret.restartTarget];
          process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
          systemd.service.serviceConfig = {
            DynamicUser = true;
            RuntimeDirectory = "holder";
            Environment = "HOME=/run/holder";
            LoadCredential = "token:${secret.path}";
            ExecStartPre = pkgs.writers.writeNu "read-retained-token" ''
              open --raw ($env.CREDENTIALS_DIRECTORY | path join token) | hash sha256 | save --force /run/holder/digest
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
          template-updated.configuration.idr.secrets.auth-header.template =
            lib.mkForce "X-API-Token: $TOKEN";
          generator-updated.configuration.idr.secrets = generator;
          root-updated.configuration.idr.secrets = generator // {salt.exec = lib.mkForce "echo two";};
          rotated.configuration.idr.secrets.api-token.sopsFile = lib.mkForce ../../testing/fixtures/runtime-secrets/updated.enc.json;
          published.configuration.idr.secrets = {
            api-token.sopsFile = lib.mkForce ./fixtures/published.enc.json;
            previous-header = lib.mkForce {template = "retired";};
          };
          forced.configuration.idr.secrets.api-token.sopsFile = lib.mkForce ./fixtures/forced.enc.json;
          retired.configuration = {
            idr.secrets.previous-header = lib.mkForce {template = "retired";};
            idr.secrets.copy = lib.mkForce {template = "retired";};
            system.services.holder.idr.secrets.previous = lib.mkForce {template = "retired";};
          };
        };
      };

      testScript = ''
        import json

        start_all()
        base = machine.succeed("readlink -f /run/current-system").strip()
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

        previous = "/run/idr-secrets/svc-holder--previous"
        copy = "/run/idr-secrets/copy"
        history = "/var/lib/nixos/idr-secret-history/history.json"
        waiter = "idr-secrets-expire.service"

        def switch(path):
            machine.succeed(path + "/bin/switch-to-configuration test", timeout=120)
            machine.wait_until_succeeds('test -z "$(systemctl list-jobs --no-legend)"')

        def started():
            return machine.succeed("systemctl show holder -p InvocationID --value").strip()

        def deadline():
            return json.loads(machine.succeed("cat /run/idr-secrets-expiry.json"))["state"]

        def check_consumers(digest):
            machine.wait_until_succeeds("test \"$(cat /run/holder/digest)\" = " + digest, timeout=20)
            machine.wait_until_succeeds(
                "test \"$(cat /run/my-app/config.sha256)\" = "
                "\"$(sha256sum < /run/idr-secrets/app-config | cut -d' ' -f1)\"", timeout=20
            )
            assert machine.succeed(f"sha256sum < {previous}").split()[0] == digest

        with subtest("install the current value once and hold it through a SOPS rotation"):
            switch(base)
            machine.succeed(f"cmp {previous} /run/secrets/api-token", f"cmp {copy} /run/secrets/copy-current")
            machine.fail("systemctl is-active " + waiter, f"runuser -u untrusted -- test -r {history}")
            assert machine.succeed(f"stat -c '%U %a' {history}").strip() == "root 600"
            check_consumers(original_token_hash)
            original = started()
            switch(base + "/specialisation/rotated")
            updated = application_state()[0]
            assert updated != original_token_hash
            assert started() == original
            check_consumers(original_token_hash)
            machine.succeed(f"cmp {previous} {copy}")
            machine.fail("cmp -s /run/idr-secrets/previous-header /run/idr-secrets/previous-header-current")
            machine.wait_for_unit(waiter)
            due = deadline()
            machine.succeed("systemctl stop " + waiter)
            machine.succeed("systemctl reload idr-secrets")
            machine.wait_for_unit(waiter)
            assert deadline() == due and started() == original

        with subtest("expiry restarts the credential reader and reloads the generated file without a deployment"):
            before = application_state()
            machine.succeed("touch /run/refuse-once /run/refuse-notifier", f"date -s @{due // 10**9 + 2}")
            machine.wait_until_succeeds("test -e /run/refused", timeout=10)
            machine.wait_until_succeeds("systemctl show -P SubState idr-secrets-notify | grep auto-restart", timeout=20)
            machine.succeed("rm /run/refuse-notifier")
            retry(lambda _: deadline() > due, timeout_seconds=20)
            check_consumers(updated)
            assert started() != original
            after = application_state()
            assert after[1] != before[1] and after[3] == before[3]
            assert machine.succeed(f"sha256sum < {copy}").split()[0] == original_token_hash
            assert 82790 <= (deadline() - due) // 10**9 <= 82810

        with subtest("a second rotation retains only the immediate predecessor across reboot"):
            switch(base)
            check_consumers(updated)
            machine.succeed(f"cmp {previous} {copy}")
            due = deadline()
            machine.shutdown()
            machine.start()
            machine.wait_for_unit("holder.service")
            machine.wait_for_unit(waiter)
            assert deadline() == due
            check_consumers(updated)
            # A stopped generation unit cannot be reloaded.
            machine.succeed("systemctl stop idr-secrets.service")
            machine.succeed(f"date -s @{due // 10**9 + 86400}")
            check_consumers(original_token_hash)
            machine.succeed("systemctl is-active idr-secrets.service")
            machine.wait_until_fails("systemctl is-active " + waiter, timeout=20)
            machine.succeed(f"cmp {previous} {copy}")

        with subtest("a forced replacement discards local, imported and derived history"):
            switch(base + "/specialisation/forced")
            check_consumers(updated)
            machine.succeed(f"cmp {previous} {copy}", f"cmp {previous} /run/secrets/api-token",
                            "cmp /run/idr-secrets/previous-header /run/idr-secrets/previous-header-current")
            machine.fail("systemctl is-active " + waiter)

        with subtest("retiring the last declaration removes its private history"):
            switch(base + "/specialisation/retired")
            machine.fail(f"test -e {history}")

        with subtest("a fresh verifier uses the published predecessor until its original deadline"):
            promoted = 4102444800
            machine.succeed(f"date -s @{promoted + 600}")
            switch(base + "/specialisation/published")
            check_consumers(original_token_hash)
            machine.succeed(f"cmp {previous} {copy}")
            machine.fail(f"test -e {history}")
            assert deadline() == (promoted + 3600) * 10**9
            machine.succeed(f"date -s @{promoted + 3601}")
            check_consumers(updated)
            machine.fail(f"cmp -s {previous} {copy}")
            machine.succeed(f"date -s @{promoted + 86401}")
            machine.wait_until_succeeds(f"cmp {previous} {copy}", timeout=20)
            machine.wait_until_fails("systemctl is-active " + waiter, timeout=20)
            machine.fail(f"test -e {history}")
      '';
    };
  };
}
