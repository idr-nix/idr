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
      }: let
        # Of the configuration that takes effect, which can replace a secret.
        token = config: {
          issuer = "http://127.0.0.1:8123";
          clientId = "ci";
          clientSecret = config.idr.secrets.api-token;
          files.token.template = "$ACCESS_TOKEN";
        };
      in {
        imports = [top.self.modules.nixos.oidc-tokens];
        idr.secrets.auth-header = {
          secrets.TOKEN = config.idr.secrets.api-token;
          template = "Authorization: Bearer $TOKEN";
        };
        systemd.services.my-app = let
          secret = config.idr.secrets.auth-header;
          app = pkgs.writers.writePython3 "my-app" {} ''
            import hashlib
            from http.server import BaseHTTPRequestHandler, HTTPServer
            import json
            import pathlib
            import signal


            def reload_config(*_args):
                secret_file = pathlib.Path("${secret.path}")
                digest = hashlib.sha256(secret_file.read_bytes())
                temporary = pathlib.Path("/run/my-app/token.sha256.tmp")
                temporary.write_text(digest.hexdigest())
                temporary.replace("/run/my-app/token.sha256")


            class Issuer(BaseHTTPRequestHandler):
                def reply(self, body):
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(json.dumps(body).encode())

                def do_GET(self):
                    self.reply({"token_endpoint": "http://127.0.0.1:8123/token"})

                def do_POST(self):
                    self.reply({"access_token": "issued", "expires_in": 3600})


            signal.signal(signal.SIGHUP, reload_config)
            reload_config()
            HTTPServer(("127.0.0.1", 8123), Issuer).serve_forever()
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
        users.users.pinned = {
          isSystemUser = true;
          group = "reserved";
          uid = 59999;
        };
        idr.privateGroups = [
          {
            name = "reserved";
            user = "pinned";
            owner = "fixed account";
          }
        ];
        users.groups.keys_external = {};
        users.groups.keys_pinned.gid = 450;
        idr.secrets.pinned.template = "fixed";
        idr.migrateSecretGroupsOnBoot = true;
        specialisation.shared.configuration.idr.secrets = {
          auth-header.group = "my-app";
          api-token.group = "my-app";
        };
        specialisation.updated.configuration = {config, ...}: {
          users.users.worker = {
            isSystemUser = true;
            group = "jobs";
          };
          idr.privateGroups = [
            {
              name = "jobs";
              owner = "worker";
              user = "worker";
            }
          ];
          idr.oidc-tokens.ci = lib.recursiveUpdate (token config) {
            files.header.template = "Bearer $ACCESS_TOKEN";
          };
          idr.secrets = {
            api-token.sopsFile = lib.mkForce ../../testing/fixtures/runtime-secrets/updated.enc.json;
            a-new.template = "added";
          };
        };
        specialisation.fewer.configuration = {config, ...}: {
          idr.oidc-tokens.ci = token config;
          systemd.services.my-app.enable = false;
        };
        specialisation.other.configuration.idr.secrets.other.template = "other";
        specialisation.full.configuration = {
          idr.privateIdRange = {
            from = 59999;
            to = 59999;
          };
          idr.secrets.full.template = "full";
        };
      };

      testScript = ''
        import json
        import shlex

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
            app_uid = int(machine.succeed("id -u my-app"))
            assert 400 <= app_uid <= 999
            assert machine.succeed("id -u pinned").strip() == "59999"
            original_hash = machine.succeed("sha256sum < /run/idr-secrets/auth-header").split()[0]
            assert machine.succeed("cat /run/my-app/token.sha256").strip() == original_hash
            original_pid = machine.succeed("systemctl show my-app -p MainPID --value").strip()
            assert original_pid != "0"

        with subtest("apply a changed secret and propagate reload without restarting the application"):
            # Only one system GID remains, but a token needs two groups.
            mapping = "/var/lib/nixos/gid-map"
            saved = json.loads(machine.succeed(f"cat {mapping}"))
            available = sorted(set(range(400, 1000)) - set(saved.values()))
            saved.update({f"retired-{i}": i for i in available[1:]})
            machine.succeed(f"printf %s {shlex.quote(json.dumps(saved))} > {mapping}")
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

        with subtest("a new private user owns persistent data independently of the group"):
            worker_uid = int(machine.succeed("id -u worker"))
            jobs_gid = gid("jobs")
            assert 55000 <= worker_uid < 59999 and 55000 <= jobs_gid < 59999
            assert int(machine.succeed("id -g worker")) == jobs_gid
            machine.succeed("install -d -o worker -g jobs -m 0700 /var/lib/jobs",
                            "runuser -u worker -- touch /var/lib/jobs/pending")

        with subtest("a token has separate private groups for reading and replacing its files"):
            reader = "keys_oidc-token-ci"
            writer = "keys_oidc-writer-ci"
            directory = "/run/idr-oidc-token-ci"
            token = directory + "/token"
            machine.wait_until_succeeds(f"grep -Fx issued {token}", timeout=30)
            reader_gid, writer_gid = gid(reader), gid(writer)
            assert 55000 <= reader_gid < 59999 and 55000 <= writer_gid < 59999
            assert len({original_gid, added, reader_gid, writer_gid}) == 4
            assert machine.succeed(f"stat -c %g {directory} {token}").split() == [str(writer_gid), str(reader_gid)]
            as_reader = f"setpriv --reuid=untrusted --regid={reader_gid} --clear-groups"
            machine.succeed(f"{as_reader} grep -Fx issued {token}")
            machine.fail(f"{as_reader} test -w {token}", f"{as_reader} test -w {directory}")
            machine.fail(f"runuser -u untrusted -- test -x {directory}")

        with subtest("an exhausted pool fails before stopping the writer"):
            writer_pid = machine.succeed("systemctl show -P MainPID idr-oidc-token-ci")
            machine.fail(f"{base}/specialisation/full/bin/switch-to-configuration test > /run/full.log 2>&1", timeout=30)
            machine.succeed("grep -F 'IDR private group range' /run/full.log")
            assert machine.succeed("systemctl show -P MainPID idr-oidc-token-ci") == writer_pid
            machine.fail("getent group keys_full")

        with subtest("restarting the writer with the issuer offline preserves its token"):
            machine.succeed(f"{as_reader} grep -Fx 'Bearer issued' {directory}/header")
            inode = machine.succeed(f"stat -c %i {token}")
            machine.succeed("systemctl stop my-app", "systemctl restart idr-oidc-token-ci", timeout=15)
            machine.succeed(f"{as_reader} grep -Fx issued {token}")
            machine.succeed(f"{base}/specialisation/fewer/bin/switch-to-configuration test", timeout=30)
            machine.wait_until_fails(f"test -e {directory}/header", timeout=10)
            assert machine.succeed(f"stat -c %i {token}") == inode
            machine.succeed(f"{as_reader} grep -Fx issued {token}")

        with subtest("reserve removed groups and restore their IDs after rollback"):
            machine.succeed(f"{base}/specialisation/other/bin/switch-to-configuration test")
            machine.fail("getent group keys_a-new", f"getent group {reader}", f"getent group {writer}")
            machine.fail(f"test -e {directory}", "getent passwd worker", "getent group jobs")
            assert gid("keys_other") not in {added, reader_gid, writer_gid}
            machine.succeed(f"{base}/specialisation/updated/bin/switch-to-configuration test")
            assert gid("keys_a-new") == added
            assert int(machine.succeed("id -u worker")) == worker_uid and gid("jobs") == jobs_gid
            machine.succeed("runuser -u worker -- test -w /var/lib/jobs/pending")
            assert (gid(reader), gid(writer)) == (reader_gid, writer_gid)
            machine.wait_until_succeeds(f"{as_reader} grep -Fx issued {token}", timeout=30)
            machine.shutdown()
            machine.start()
            machine.wait_for_unit("my-app.service")
            assert gid("keys_auth-header") == original_gid
            assert int(machine.succeed("id -u my-app")) == app_uid

        with subtest("move only active runtime secret groups from the old pool at boot"):
            external = gid("keys_external")
            machine.succeed(f"{base}/specialisation/shared/bin/switch-to-configuration test")
            machine.fail("getent group keys_auth-header", "getent group keys_api-token")
            # Restore the reservations of a machine that predates the pool.
            saved = json.loads(machine.succeed(f"cat {mapping}"))
            legacy = ["keys_auth-header", "keys_api-token", "keys_retired"]
            for name, number in zip(legacy, available[1:]):
                saved[name] = saved.pop(f"retired-{number}")
            machine.succeed(f"printf %s {shlex.quote(json.dumps(saved))} > {mapping}")
            machine.succeed(f"{base}/bin/switch-to-configuration test")
            assert [gid(name) for name in legacy[:2]] == available[1:3]
            # One group survives in /etc/group. Only the map survives for
            # the other, as when a machine resets its root.
            machine.succeed("sed -i '/^keys_api-token:/d' /etc/group")
            machine.shutdown()
            machine.start()
            machine.wait_for_unit("my-app.service")
            machine.wait_until_succeeds("test -s /run/my-app/token.sha256")
            moved = json.loads(machine.succeed(f"cat {mapping}"))
            for name in legacy[:2]:
                assert 55000 <= gid(name) < 59999 and gid(name) == moved[name]
                assert saved[name] not in moved.values()
            assert moved["keys_retired"] == saved["keys_retired"]
            assert gid("keys_external") == external and gid("keys_pinned") == 450
            assert machine.succeed("cat /run/my-app/token.sha256").strip() == original_hash
            machine.succeed(f"{base}/specialisation/shared/bin/switch-to-configuration test")
            machine.succeed(f"{base}/bin/switch-to-configuration test")
            assert all(gid(name) == moved[name] for name in legacy[:2])
      '';
    };
  };
}
