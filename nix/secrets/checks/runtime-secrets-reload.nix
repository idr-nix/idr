top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.runtime-secrets-reload = pkgs.testers.runNixOSTest {
      imports = [
        (lib.modules.importApply ./fixtures/runtime-secrets-fixture.nix {
          inherit top;
          # Generation switching is not supported by the nspawn test harness.
          useVM = true;
        })
      ];

      name = "runtime-secrets-reload";

      defaults = {
        config,
        pkgs,
        ...
      }: {
        idr.secrets.auth-header = {
          secrets.TOKEN = config.idr.secrets.api-token;
          template = "Authorization: Bearer $TOKEN";
        };
        systemd.services.my-app = let
          secret = config.idr.secrets.auth-header;
          app = pkgs.writers.writePython3 "my-app" {} ''
            import hashlib
            import pathlib
            import signal


            def reload_config(*_args):
                secret_file = pathlib.Path("${secret.path}")
                digest = hashlib.sha256(secret_file.read_bytes())
                temporary = pathlib.Path("/run/my-app/token.sha256.tmp")
                temporary.write_text(digest.hexdigest())
                temporary.replace("/run/my-app/token.sha256")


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
        users.groups.reserved.gid = 59999;
        specialisation.updated.configuration.idr.secrets = {
          api-token.sopsFile = lib.mkForce ../../testing/fixtures/runtime-secrets/updated.enc.json;
          a-new.template = "added";
        };
        specialisation.other.configuration.idr.secrets.other.template = "other";
      };

      testScript = ''
        start_all()
        machine.wait_for_unit("my-app.service")
        machine.wait_until_succeeds("test -s /run/my-app/token.sha256")

        with subtest("read a generated secret through the service's supplementary group"):
            base = machine.succeed("readlink -f /run/current-system").strip()
            def gid(name):
                return int(machine.succeed(f"getent group {name}").split(":")[2])

            original_gid = gid("keys_auth-header")
            assert 55000 <= original_gid < 59999
            assert 400 <= gid("my-app") <= 999
            original_hash = machine.succeed("sha256sum < /run/idr-secrets/auth-header").split()[0]
            assert machine.succeed("cat /run/my-app/token.sha256").strip() == original_hash
            original_pid = machine.succeed("systemctl show my-app -p MainPID --value").strip()
            assert original_pid != "0"

        with subtest("apply a changed secret and propagate reload without restarting the application"):
            machine.succeed(
                "/run/current-system/specialisation/updated/bin/switch-to-configuration test",
                timeout=180,
            )
            machine.wait_for_unit("my-app.service")
            updated_hash = machine.succeed("sha256sum < /run/idr-secrets/auth-header").split()[0]
            assert updated_hash != original_hash
            machine.wait_until_succeeds(
                "test \"$(cat /run/my-app/token.sha256)\" = " + updated_hash
            )
            assert machine.succeed("systemctl show my-app -p MainPID --value").strip() == original_pid
            assert gid("keys_auth-header") == original_gid
            added = gid("keys_a-new")
            assert 55000 <= added < 59999

        with subtest("reserve removed groups and restore their IDs after rollback"):
            machine.succeed(f"{base}/specialisation/other/bin/switch-to-configuration test")
            machine.fail("getent group keys_a-new")
            assert gid("keys_other") != added
            machine.succeed(f"{base}/specialisation/updated/bin/switch-to-configuration test")
            assert gid("keys_a-new") == added
            machine.shutdown()
            machine.start()
            machine.wait_for_unit("my-app.service")
            assert gid("keys_auth-header") == original_gid
      '';
    };
  };
}
