top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.preset-container-secrets = pkgs.testers.runNixOSTest {
      imports = [
        (lib.modules.importApply ./fixtures/preset-container-fixture.nix {inherit top;})
      ];

      name = "preset-container-secrets";

      nodes.machine = {config, ...}: let
        hostAccounts = ["host-only" "shared-app"];
      in {
        # Deliberately public test key; the container receives the normal read-only mount.
        environment.etc."ssh/test-container-host-key" = {
          source = ./fixtures/preset-container/ssh_host_ed25519_key;
          mode = "0400";
        };
        system.activationScripts.setupSecrets.deps = ["etc"];
        sops = {
          age.sshKeyPaths = lib.mkForce ["/etc/ssh/test-container-host-key"];
          gnupg.sshKeyPaths = [];
          secrets = lib.genAttrs hostAccounts (owner: {
            inherit owner;
            mode = "0440";
            sopsFile = ./fixtures/preset-container/initial.enc.json;
            key = "api_token";
            format = "json";
          });
        };
        users.users = lib.genAttrs hostAccounts (group: {
          inherit group;
          isSystemUser = true;
        });
        users.groups = lib.genAttrs hostAccounts (_: {});
        idr.secrets = {
          api-token = {
            sopsFile = ./fixtures/preset-container/initial.enc.json;
            key = "api_token";
            format = "json";
          };
          auth-header = {
            secrets.TOKEN = config.idr.secrets.api-token;
            template = "Authorization: Bearer $TOKEN";
          };
          previous-token.previousOf = config.idr.secrets.api-token;
        };

        containers.example.config = {
          config,
          pkgs,
          ...
        }: {
          users.users.my-app = {
            isSystemUser = true;
            group = "my-app";
          };
          users.groups.my-app = {};
          users.users.renamed = {
            name = "shared-app";
            isSystemUser = true;
            group = "shared-app";
          };
          idr.systemd.services.my-app = {
            environment.AUTH_HEADER = config.idr.secrets.auth-header;
            reloadOnEnvironmentChange = false;
          };
          systemd.services.my-app = {
            wantedBy = ["multi-user.target"];
            serviceConfig = {
              User = "my-app";
              Group = "my-app";
              RuntimeDirectory = "my-app";
              ExecStart = pkgs.writers.writePython3 "container-app" {} ''
                import hashlib
                import os
                import pathlib
                import signal

                digest = hashlib.sha256(os.environ["AUTH_HEADER"].encode()).hexdigest()
                pathlib.Path("/run/my-app/header.sha256").write_text(digest)
                while True:
                    signal.pause()
              '';
            };
          };
        };

        specialisation.updated.configuration = {config, ...}: {
          idr.secrets.api-token.sopsFile = lib.mkForce ./fixtures/preset-container/updated.enc.json;
          services.nginx = {
            enable = true;
            virtualHosts.issuer = {
              listen = [
                {
                  addr = "127.0.0.1";
                  port = 8123;
                }
              ];
              extraConfig = "default_type application/json;";
              locations."/.well-known/openid-configuration".return = ''200 '{"token_endpoint":"http://127.0.0.1:8123/token"}' '';
              locations."/token".return = ''200 '{"access_token":"issued","expires_in":3600}' '';
            };
          };
          idr.oidc-tokens.ci = {
            issuer = "http://127.0.0.1:8123";
            clientId = "ci";
            # An inline SOPS source is installed in the container even
            # though the host's token client is absent there.
            clientSecret = {
              sopsFile = ./fixtures/preset-container/updated.enc.json;
              key = "api_token";
              format = "json";
            };
            files.token.template = "$ACCESS_TOKEN";
          };
          idr.secrets.alias = config.idr.oidc-tokens.ci.files.token;
          idr.secrets.previous.previousOf = config.idr.secrets.alias;
          idr.secrets.authorization = {
            secrets.TOKEN = config.idr.secrets.alias;
            template = "Bearer $TOKEN";
          };
          idr.secrets.request.secrets.HEADER = config.idr.secrets.authorization;
          assertions = [
            {
              assertion = lib.any (group: group.name == config.idr.oidc-tokens.ci.clientSecret.group) config.containers.example.config.idr.privateGroups;
              message = "The container would allocate a host SOPS group from the system pool.";
            }
            {
              assertion = let
                inherited = config.containers.example.config.idr.secrets;
              in
                lib.all (name: !(inherited ? ${name})) ["oidc-token-ci-token" "alias" "previous" "authorization" "request"];
              message = "A container inherited a host token or a secret that needs it.";
            }
          ];
        };
      };

      testScript = ''
        import hashlib

        start_all()
        machine.wait_for_unit("container@example.service")
        container = "nixos-container run example -- "
        machine.wait_until_succeeds(container + "systemctl is-active my-app.service")
        machine.wait_until_succeeds(container + "test -s /run/my-app/header.sha256")

        def check_owners():
            owners = machine.succeed(
                container + "stat -c '%U:%G:%a' /run/secrets/host-only /run/secrets/shared-app"
            ).split()
            assert owners == ["root:host-only:440", "shared-app:shared-app:440"], owners

        # Only the running process has the marker: the unit names the variable.
        marker = "987654321"
        systemd = "org.freedesktop.systemd1"
        restricted = "runuser -u shared-app -- "
        trusted = "setpriv --reuid=shared-app --regid=shared-app --groups=proc "
        list_unit = f"busctl call {systemd} /org/freedesktop/systemd1 {systemd}.Manager GetUnitProcesses s "

        def check_process_privacy():
            pid = machine.succeed("systemctl show probe --property=MainPID --value").strip()
            process = f"cat /proc/{pid}/cmdline"
            calls = [
                list_unit + "probe.service",
                f"busctl call {systemd} /org/freedesktop/systemd1/unit/probe_2eservice {systemd}.Service GetProcesses",
            ]
            for command in [process, *calls]:
                for reader in ["", trusted]:
                    assert marker in machine.succeed(reader + command), (reader, command)
            machine.fail(restricted + process)
            for call in calls:
                assert "Access denied" in machine.fail(restricted + call + " 2>&1")
            status = machine.succeed(restricted + "systemctl status probe 2>&1")
            assert "active (running)" in status and marker not in status, status

        with subtest("only root and the proc group see the processes of other accounts"):
            machine.succeed(
                f"echo MARKER={marker} >/run/probe.env",
                "systemd-run --unit=probe --uid=host-only --property=Type=exec "
                "--property=EnvironmentFile=/run/probe.env sleep '$MARKER'",
            )
            check_process_privacy()
            machine.succeed(container + list_unit + "my-app.service")
            machine.fail(container + "runuser -u my-app -- " + list_unit + "my-app.service")

        with subtest("root owns the secret of an account that only the host has"):
            machine.succeed("getent passwd host-only")
            machine.fail(container + "getent passwd host-only")
            check_owners()

        with subtest("inherit host SOPS sources and generated service environment inside the container"):
            initial_hash = hashlib.sha256(b"Authorization: Bearer container-first-value").hexdigest()
            (
                application_hash,
                container_header_hash,
                mount_options,
                application_pid,
                host_header_hash,
                leader,
            ) = [line.strip() for line in machine.succeed("""
                set -e
                nixos-container run example -- sh -ec '
                    cat /run/my-app/header.sha256
                    echo
                    sha256sum /run/idr-secrets/auth-header
                    findmnt -n -o OPTIONS /etc/ssh/test-container-host-key
                    systemctl show my-app -p MainPID --value
                '
                sha256sum /run/idr-secrets/auth-header
                machinectl show example -p Leader --value
            """).splitlines()]
            assert application_hash == initial_hash
            assert container_header_hash.split()[0] == initial_hash
            assert host_header_hash.split()[0] == initial_hash
            assert "ro" in mount_options.split(",")
            assert leader not in ["", "0"] and application_pid not in ["", "0"]

        with subtest("deploy a changed host secret without restarting the container"):
            # A machine that booted without the restriction gets it from the switch.
            machine.succeed("mount -o remount,hidepid=0 /proc")
            machine.succeed(
                "/run/current-system/specialisation/updated/bin/switch-to-configuration test",
                timeout=300,
            )
            updated_hash = hashlib.sha256(b"Authorization: Bearer container-updated-value").hexdigest()
            machine.wait_until_succeeds(
                "test \"$(" + container + "cat /run/my-app/header.sha256)\" = " + updated_hash,
                timeout=180,
            )
            host_header_hash, updated_leader, updated_pid = [
                line.strip() for line in machine.succeed("""
                    set -e
                    sha256sum /run/idr-secrets/auth-header
                    machinectl show example -p Leader --value
                    nixos-container run example -- systemctl show my-app -p MainPID --value
                """).splitlines()
            ]
            assert host_header_hash.split()[0] == updated_hash
            assert updated_leader == leader
            assert updated_pid not in ["", "0", application_pid]
            check_owners()
            check_process_privacy()

        with subtest("a token added to the host stays local along with its dependent secrets"):
            machine.wait_until_succeeds("grep -F 'Bearer issued' /run/idr-secrets/request", timeout=45)
            machine.fail(container + "test -e /run/idr-oidc-token-ci",
                         container + "test -e /run/idr-secrets/request",
                         container + "getent group keys_oidc-token-ci",
                         container + "getent group keys_oidc-writer-ci")

        with subtest("a fresh container root retains the old credential over the host's rotation"):
            previous = "/run/idr-secrets/previous-token"
            old = hashlib.sha256(b"container-first-value").hexdigest()
            assert machine.succeed(container + "sha256sum " + previous).split()[0] == old
            machine.succeed("systemctl stop container@example.service",
                            "mv /var/lib/nixos-containers/example /var/lib/former-example",
                            "systemctl start container@example.service")
            machine.wait_until_succeeds(container + "systemctl is-active my-app.service")
            assert machine.succeed(container + "sha256sum " + previous).split()[0] == old
            machine.fail(container + "cmp " + previous + " /run/secrets/api-token")
      '';
    };
  };
}
