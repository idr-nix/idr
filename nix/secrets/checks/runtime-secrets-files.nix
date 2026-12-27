top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.runtime-secrets-files = pkgs.testers.runNixOSTest {
      imports = [
        (lib.modules.importApply ./fixtures/runtime-secrets-fixture.nix {
          inherit top;
          useVM = !pkgs.stdenv.hostPlatform.isLinux;
        })
      ];

      name = "runtime-secrets-files";

      defaults = {
        config,
        pkgs,
        ...
      }: let
        # Shows the token that it started with.
        late = name: {
          wantedBy = ["multi-user.target"];
          serviceConfig.RuntimeDirectory = name;
          script = ''
            printf '%s' "''${TOKEN-none}" > "$RUNTIME_DIRECTORY/token"
            exec sleep infinity
          '';
        };
        optional.serviceConfig.EnvironmentFile = "-${config.idr.secrets.issued-env.path}";
      in {
        environment.systemPackages = [pkgs.jq];

        # Consumers of a token that comes only after they started.
        idr.systemd.services = {
          late-required.environment.TOKEN = config.idr.secrets.issued-token;
          late-reloading = {
            environment.TOKEN = config.idr.secrets.issued-token;
            reloadOnEnvironmentChange = true;
          };
        };
        idr.secrets-restarts =
          map (service: {
            inherit service;
            target = config.idr.secrets.issued-env.restartTarget;
          })
          ["late-optional" "late-stopped" "late-crashed"];
        systemd.services.late-required = lib.mkMerge [
          (late "late-required")
          {
            serviceConfig.Restart = "always";
            # Its attempts still count when the token comes.
            startLimitIntervalSec = 600;
          }
        ];
        systemd.services.late-reloading = lib.mkMerge [
          (late "late-reloading")
          {reload = ''printf '%s' "$TOKEN" > "$RUNTIME_DIRECTORY/reloaded"'';}
        ];
        systemd.services.late-optional = lib.mkMerge [(late "late-optional") optional];
        systemd.services.late-stopped = lib.mkMerge [(late "late-stopped") optional];
        systemd.services.late-crashed = lib.mkMerge [
          optional
          {
            wantedBy = ["multi-user.target"];
            script = "exit 1";
          }
        ];

        idr.secrets = {
          issued-token.path = "/run/issued/token";
          issued-env.secrets.TOKEN = config.idr.secrets.issued-token;
          api-document = {
            sopsFile = ../../testing/fixtures/runtime-secrets/initial.enc.json;
            format = "json";
            key = "";
            path = "/run/api-document.json";
          };
          auth-header = {
            secrets.TOKEN = config.idr.secrets.api-token;
            template = "Authorization: Bearer $TOKEN; $UNDECLARED";
          };
          app-config = {
            secrets.TOKEN = config.idr.secrets.api-token;
            exec = pkgs.writers.writeNu "app-config" ''
              {token: $env.TOKEN} | to json
            '';
          };
          output-file = {
            secrets.HEADER = config.idr.secrets.auth-header;
            exec = ''
              printf '%s' "$HEADER" > "$out"
              printf 'stdout is ignored when the generator writes to $out'
            '';
          };
          api-token-alias = config.idr.secrets.api-token;
          # Put the reader first alphabetically to exercise dependency order.
          before.previousOf = config.idr.secrets.binary;
          binary.exec = pkgs.writers.writeNu "binary-secret" ''
            0x[00 41 FF 0A 0A] | save --force $env.out
          '';
          # Files that an application keeps, one in a directory owned by an
          # unprivileged user, and a public file in the store.
          carrier-key.path = "/var/lib/carrier/tls/key.pem";
          carrier-previous = {
            # The writer exposes a reference and signals its own target.
            previousOf = {
              inherit (config.idr.secrets.carrier-key) path group restartTarget;
              reloadTarget = "carrier-published.target";
            };
            retainFor = 5;
          };
          carrier-ca = {
            path = "/var/lib/carrier/ca.pem";
            group = "my-app";
          };
          owned-key.path = "/var/lib/carrier-owned/tls/key.pem";
          public-file.path = ../../testing/fixtures/runtime-secrets/initial.enc.json;
          previous-public.previousOf = config.idr.secrets.public-file;
          nested = {
            secrets = {
              TOKEN = config.idr.secrets.api-token-alias;
              DOCUMENT = {
                sopsFile = ../../testing/fixtures/runtime-secrets/initial.enc.json;
                format = "json";
                key = "api_token";
              };
            };
            template = "$TOKEN $DOCUMENT";
          };
        };

        system.services.report = let
          apiToken = config.idr.secrets.api-token;
          document = {
            sopsFile = ../../testing/fixtures/runtime-secrets/initial.enc.json;
            format = "json";
            key = "api_token";
          };
          oneshot = {
            Type = "oneshot";
            RemainAfterExit = true;
            Restart = "no";
          };
        in
          {config, ...}: {
            idr.secrets = {
              token = apiToken;
              inherit document;
              key-file.path = "/var/lib/carrier/tls/key.pem";
            };
            process.argv = [
              (pkgs.writeShellScript "report" ''
                cat "$CREDENTIALS_DIRECTORY/token" "$CREDENTIALS_DIRECTORY/document" > /run/report/secrets
              '')
            ];
            systemd.service.serviceConfig =
              oneshot
              // {
                DynamicUser = true;
                RuntimeDirectory = "report";
                LoadCredential = [
                  "token:${config.idr.secrets.token.path}"
                  "document:${config.idr.secrets.document.path}"
                ];
              };
            services.child = {
              idr.secrets.token = document;
              process.argv = ["${pkgs.coreutils}/bin/true"];
              systemd.service.serviceConfig = oneshot;
            };
          };

        systemd.targets.carrier-published.wantedBy = ["multi-user.target"];
        systemd.services.late-reader = let
          secret = config.idr.secrets.carrier-previous;
        in {
          wantedBy = ["multi-user.target"];
          wants = [secret.reloadTarget];
          after = [secret.reloadTarget];
          unitConfig.ReloadPropagatedFrom = [secret.reloadTarget];
          serviceConfig = {
            DynamicUser = true;
            RuntimeDirectory = "late-reader";
            RuntimeDirectoryMode = "0700";
            SupplementaryGroups = [secret.group];
            ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
            ExecReload = "${pkgs.coreutils}/bin/cp -f ${secret.path} /run/late-reader/value";
          };
        };

        systemd.services.my-app = let
          secret = config.idr.secrets.app-config;
        in {
          wantedBy = ["multi-user.target"];
          wants = [secret.restartTarget];
          after = [secret.restartTarget];
          partOf = [secret.restartTarget];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            User = "my-app";
            Group = "my-app";
            SupplementaryGroups = [secret.group];
            RuntimeDirectory = "my-app";
          };
          path = [pkgs.jq pkgs.coreutils];
          script = ''
            jq -jr .token ${secret.path} | sha256sum > /run/my-app/token.sha256
          '';
        };
      };

      testScript = {
        nodes,
        containers,
        ...
      }: let
        inherit ((nodes // containers).machine) idr system;
        inherit (idr) secrets;
        report = system.services.report.idr.secrets;
      in ''
        start_all()
        machine.wait_for_unit("my-app.service")

        with subtest("read a SOPS source and a generated JSON file as the application user"):
            token_hash = machine.succeed("sha256sum < /run/secrets/api-token").split()[0]
            assert token_hash == "c841d8abfb5c205cd4db6da8926ad7555646e11538d9d58fa7e46c80b0fc3731"
            app_hash = machine.succeed("cat /run/my-app/token.sha256").split()[0]
            assert app_hash == token_hash
            document_hash = machine.succeed("jq -jr .api_token /run/api-document.json | sha256sum").split()[0]
            assert document_hash == token_hash

        with subtest("substitute declared variables and let the output file take precedence"):
            machine.succeed(
                "(printf '%s' 'Authorization: Bearer '; cat /run/secrets/api-token; "
                "printf '%s' '; $UNDECLARED') | cmp - /run/idr-secrets/auth-header"
            )
            machine.succeed("cmp /run/idr-secrets/auth-header /run/idr-secrets/output-file")

        with subtest("read an alias and a nested source in a generated file"):
            machine.succeed(
                "(cat /run/secrets/api-token; printf ' '; cat /run/secrets/nested-DOCUMENT) | cmp - /run/idr-secrets/nested",
                "cmp /run/secrets/api-token /run/secrets/nested-DOCUMENT",
                "test ! -e /run/secrets/api-token-alias",
                "test ! -e /run/idr-secrets/api-token-alias",
            )

        with subtest("retain a generated binary value without text conversion"):
            machine.succeed("test $(stat -c %s /run/idr-secrets/binary) -eq 5",
                            "cmp /run/idr-secrets/binary /run/idr-secrets/before",
                            "cmp ${secrets.public-file.path} /run/idr-secrets/previous-public")

        with subtest("provide a modular service's references and sources under its unit name"):
            machine.wait_for_unit("report.service")
            machine.succeed(
                "cat /run/secrets/api-token /run/secrets/api-token | cmp - /run/report/secrets",
                "cmp /run/secrets/api-token /run/secrets/svc-report--document",
                "cmp /run/secrets/api-token /run/secrets/svc-report-child--token",
                "test ! -e /run/secrets/svc-report--token",
                "test ! -e /run/idr-secrets/svc-report--token",
            )

        with subtest("restrict each file to root and its declared secret group"):
            assert machine.succeed("su -s /bin/sh untrusted -c 'id -un'").strip() == "untrusted"
            secret_groups = set()
            for path in [
                "/run/secrets/api-token",
                "/run/api-document.json",
                "/run/idr-secrets/auth-header",
                "/run/idr-secrets/app-config",
                "/run/idr-secrets/output-file",
                "/run/secrets/nested-DOCUMENT",
                "/run/idr-secrets/nested",
                "/run/secrets/svc-report--document",
                "/run/secrets/svc-report-child--token",
                "/run/idr-secrets/binary",
                "/run/idr-secrets/before",
            ]:
                owner, group, mode = machine.succeed(f"stat -Lc '%U %g %a' {path}").split()
                assert owner == "root" and mode == "440"
                assert group not in secret_groups
                secret_groups.add(group)
                machine.fail(f"su -s /bin/sh untrusted -c 'cat {path} >/dev/null'")
            machine.fail("su -s /bin/sh my-app -c 'cat /run/secrets/api-token >/dev/null'")

        with subtest("let an application keep a file in a directory of the secret's group"):
            # Every use of one file is one secret.
            assert "${report.key-file.group}" == "${secrets.carrier-key.group}"
            assert "${secrets.carrier-ca.group}" == "my-app"
            # The build sandbox refuses the directory's setgid bit.
            machine.succeed(
                "stat -c '%U %G %a' /var/lib/carrier/tls | grep -Ex 'root ${secrets.carrier-key.group} 2?770'",
                "systemd-run --wait -p User=my-app -p SupplementaryGroups=${secrets.carrier-key.group} -p UMask=0027 "
                "/bin/sh -c 'echo key > /var/lib/carrier/tls/key.pem'",
                "test -f ${secrets.public-file.path}",
                "getent group ${secrets.public-file.group}",
            )
            machine.fail("grep -F /nix/store /etc/tmpfiles.d/idr-secrets.conf")

        with subtest("follow a late file through its writer's reload and expire without another reload"):
            old = "/run/idr-secrets/carrier-previous"
            current = "/var/lib/carrier/tls/key.pem"
            value = "/run/late-reader/value"
            reload_key = "systemctl reload carrier-published.target"
            machine.wait_for_unit("late-reader.service")
            machine.fail(f"test -e {old}", f"test -e {value}")
            machine.succeed(reload_key)
            machine.wait_until_succeeds(f"cmp {value} {current}", timeout=10)
            machine.succeed(f"echo next > {current}", reload_key)
            machine.wait_for_unit("idr-secrets-expire.service", timeout=10)
            machine.succeed(f"grep -Fx key {old}", f"cmp {value} {old}")
            machine.wait_until_succeeds(f"cmp {value} {current}", timeout=20)
            machine.wait_until_fails("systemctl is-active idr-secrets-expire.service", timeout=10)

        with subtest("bring a late first environment to services that run or failed without it, and to no others"):
            reload_token = "systemctl reload ${secrets.issued-token.reloadTarget}"

            def show(unit, name):
                return machine.succeed(f"systemctl show {unit}.service -p {name} --value").strip()

            def wait_for_token(token, files):
                for file in files:
                    machine.wait_until_succeeds(f"grep -Fx {token} /run/{file}", timeout=30)

            wait_for_token("none", ["late-optional/token", "late-stopped/token"])
            machine.succeed("systemctl stop late-stopped.service")
            machine.wait_until_succeeds(
                "journalctl -u late-required.service | grep -F 'Start request repeated too quickly'", timeout=30
            )
            for unit, result in [("late-required", "start-limit-hit"), ("late-reloading", "resources"), ("late-crashed", "exit-code")]:
                assert (show(unit, "SubState"), show(unit, "Result")) == ("failed", result), unit
            crashed = show("late-crashed", "InvocationID")

            machine.succeed("printf first > /run/issued/token", reload_token)
            wait_for_token("first", ["late-optional/token", "late-required/token", "late-reloading/token"])

            reloading = show("late-reloading", "MainPID")
            machine.succeed("printf second > /run/issued/token", reload_token)
            wait_for_token("second", ["late-optional/token", "late-required/token", "late-reloading/reloaded"])
            assert show("late-reloading", "MainPID") == reloading
            assert show("late-stopped", "SubState") == "dead"
            assert show("late-crashed", "SubState") == "failed"
            assert show("late-crashed", "InvocationID") == crashed

        with subtest("give kept files their group at a deployment, but leave existing directories"):
            machine.succeed(
                "echo ca > /var/lib/carrier/ca.pem",
                "chgrp root /var/lib/carrier/ca.pem",
                "chmod g-w /var/lib/carrier/tls",
                "chown my-app /var/lib/carrier-owned",
                "echo key > /var/lib/carrier-owned/tls/key.pem",
                "systemctl restart systemd-tmpfiles-resetup.service",
                "stat -c '%U %G %a' /var/lib/carrier/tls/key.pem | grep -Fx 'my-app ${secrets.carrier-key.group} 640'",
                "stat -c %G /var/lib/carrier/ca.pem | grep -Fx my-app",
                "stat -c '%U %G %a' /var/lib/carrier/tls | grep -Ex 'root ${secrets.carrier-key.group} 2?750'",
                # A file below a directory of an unprivileged user is refused
                # without failing the deployment.
                "journalctl -u systemd-tmpfiles-resetup.service | grep -F 'unsafe path transition'",
            )
      '';
    };
  };
}
