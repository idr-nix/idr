top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.forgejo-runner = pkgs.testers.runNixOSTest {
      name = "forgejo-runner";
      nodes.machine = {
        config,
        pkgs,
        ...
      }: let
        builds = config.system.services.builds.idr.nix-daemon;
        storage = {
          STORAGE_TYPE = "minio";
          MINIO_ENDPOINT = "127.0.0.1:9000";
          MINIO_USE_SSL = false;
          MINIO_BUCKET = "actions";
          MINIO_BUCKET_LOOKUP = "path";
          MINIO_ACCESS_KEY_ID = "forgejo";
          MINIO_SECRET_ACCESS_KEY = config.idr.secrets.storage;
          SERVE_DIRECT = false;
        };
        cache = label: port: {
          imports = [top.self.modules.service.forgejo-runner-cache];
          idr.network.join = "ci";
          idr.forgejo-runner-cache = {
            inherit port;
            secret.exec = "head -c36 /proc/sys/kernel/random/uuid";
            clients.${label} = {};
          };
        };
        grant = label: config.system.services."${label}-cache".idr.forgejo-runner-cache.clients.${label}.module;
        runner = label: {
          config,
          options,
          ...
        }: let
          client = config.idr.forgejo-runner-cache-client.${label};
        in {
          imports = [top.self.modules.service.forgejo-runner (grant label)];
          idr.network.join = "ci";
          systemd.service.unitConfig.ConditionPathExists = "/run/runner-token";
          idr.forgejo-runner = {
            url = "http://127.0.0.1:3000/";
            scope.repository = "acme/site";
            token = {
              path = "/run/runner-token";
              group = "root";
              restartTarget = "runner-token-restart.target";
              reloadTarget = "runner-token-reload.target";
            };
            packages = options.idr.forgejo-runner.packages.default ++ [pkgs.jq];
            settings.runner.labels = ["${label}:host" "shared:host"];
            settings.cache = {
              enabled = true;
              host = "127.0.0.1";
              external_server = client.url;
              inherit (client) secret;
            };
            pollInterval = 1;
          };
        };
        # Move the inputs so a worker that still uses the submitter's paths fails.
        executor = {
          argv,
          inputs,
          onAccepted,
          onStarted,
          ...
        }: [
          (toString (pkgs.writers.writeNu "test-executor" ''
            ^${onAccepted} example-id
            while not ("/run/allocate" | path exists) { sleep 100ms }
            ^${onStarted}
            while not ("/run/launch" | path exists) {
              if ("/run/no-task" | path exists) { exit 2 }
              sleep 100ms
            }
            let destination = mktemp -d -p $env.PWD "allocation.XXXXXX"
            for name in ${builtins.toJSON inputs} {
              let target = $destination | path join $name
              mkdir ($target | path dirname)
              mv $name $target
            }
            cd $destination
            let command = ${builtins.toJSON argv}
            exec $command.0 ...($command | skip 1)
          ''))
        ];
      in {
        imports = with top.self.modules.nixos; [sops secrets systemd mesh nix-daemon];
        _module.args.inputs = top.inputs;
        virtualisation.memorySize = 2048;
        environment.systemPackages = [pkgs.git pkgs.unzip];
        nix.settings.experimental-features = ["nix-command"];
        idr.network.namespaces.ci = {};
        idr.network.namespaces.builds = {};
        idr.secrets.storage.exec = "head -c36 /proc/sys/kernel/random/uuid";
        system.services = {
          objects = {
            idr.network.join = "ci";
            idr.secrets-used = [config.idr.secrets.storage];
            idr.secrets-restarts = [config.idr.secrets.storage.restartTarget];
            process.argv = [(lib.getExe pkgs.rustfs) "--address" storage.MINIO_ENDPOINT "/var/lib/objects"];
            systemd.service = {
              environment = {
                RUSTFS_ACCESS_KEY = storage.MINIO_ACCESS_KEY_ID;
                RUSTFS_SECRET_KEY_FILE = "/run/credentials/objects.service/key";
                RUSTFS_CONSOLE_ENABLE = "false";
                RUSTFS_OBS_LOG_DIRECTORY = "/var/lib/objects/logs";
              };
              serviceConfig = {
                DynamicUser = true;
                StateDirectory = "objects";
                LoadCredential = ["key:${config.idr.secrets.storage.path}"];
              };
            };
          };
          forge = {config, ...}: {
            imports = [top.self.modules.service.forgejo];
            idr.network.join = "ci";
            systemd.service.after = ["objects.service"];
            idr.forgejo.settings = {
              "storage.actions_log" = storage;
              "actions.artifacts" = storage;
            };
            idr.secrets.organization.exec = "head -c36 /proc/sys/kernel/random/uuid";
            idr.secrets.repository.exec = "head -c36 /proc/sys/kernel/random/uuid";
            idr.forgejo.organizations.acme = {
              actions = {
                secrets.ACCESS = config.idr.secrets.organization;
                variables.SCOPE = "organization";
              };
              repositories.site = {
                settings = {
                  private = true;
                  has_actions = true;
                };
                actions = {
                  secrets.ACCESS = config.idr.secrets.repository;
                  secrets.PUBLISH = config.idr.secrets.repository;
                  variables.SCOPE = "repository";
                  variables.CHANNEL = "staging";
                };
              };
            };
          };
          builds = {
            imports = [top.self.modules.service.nix-daemon];
            idr.network.join = "builds";
            idr.nix-daemon.root = "/srv/builds";
            idr.nix-daemon.settings.substituters = [];
          };
          small-cache = cache "small" 9701;
          large-cache = cache "large" 9702;
          direct = {
            imports = [(runner "small")];
            idr.forgejo-runner = {
              packages = [config.nix.package pkgs.zip];
              settings.runner.envs.NIX_REMOTE = builds.store;
            };
            systemd.services."job@".serviceConfig.SupplementaryGroups = [builds.group];
          };
          batch = {config, ...}: {
            imports = [(runner "large")];
            idr.secrets.ci.exec = "printf fixture-value";
            idr.forgejo-runner = {
              inherit executor;
              settings.runner.envs.CI_FIXTURE = config.idr.secrets.ci;
            };
          };
        };
        specialisation.rotated.configuration.system.services.forge = {config, ...}: {
          idr.secrets.repository.exec = lib.mkForce "head -c36 /proc/sys/kernel/random/uuid | tr -d -";
          idr.forgejo.organizations.acme.repositories.site.actions = lib.mkForce {
            secrets.PUBLISH = config.idr.secrets.repository;
            variables.CHANNEL = "production";
          };
        };
      };
      testScript = {nodes, ...}: let
        s3 = nodes.machine.system.services.forge.idr.forgejo.settings."actions.artifacts";
        caches = lib.genAttrs ["small" "large"] (label: nodes.machine.system.services."${label}-cache".idr.forgejo-runner-cache);
      in ''
        import json, shlex, textwrap
        import xml.etree.ElementTree as ET

        machine.start()
        machine.succeed("systemctl start idr-service-slices.service")
        applied = "grep -q '^idr_forgejo_apply_failing 0' /run/forgejo-forge/apply.prom"
        machine.wait_until_succeeds(applied, timeout=60)
        machine.succeed("install -m 0400 /var/lib/private/forgejo-forge/admin.token /run/runner-token",
                        "systemctl start direct batch",
                        "git init -b main /tmp/site",
                        "mkdir -p /tmp/site/.forgejo/workflows")
        inside = 'nsenter --target "$(systemctl show forge.service --property=MainPID --value)" --net --'
        auth = "Authorization: token $(cat /run/runner-token)"
        url = "http://127.0.0.1:3000"

        def api(path, method="GET", data=None, archive=False):
            body = "" if data is None else " --json " + shlex.quote(json.dumps(data))
            request = f'echo "{auth}" | {inside} curl -fsS -X {method} -H @-{body} {url}/api/v1/repos/acme/site/actions/{path}'
            if archive:
                return machine.succeed(f"{request} -o /tmp/archive.zip && unzip -p /tmp/archive.zip")
            result = machine.succeed(request)
            return json.loads(result) if result else None

        def push(label, last="true"):
            workflow = f"""on: push
        jobs:
          build:
            runs-on: {label}
            env:
              ACCESS: ''${{{{ secrets.ACCESS }}}}
              PUBLISH: ''${{{{ secrets.PUBLISH }}}}
              SCOPE: ''${{{{ vars.SCOPE }}}}
              CHANNEL: ''${{{{ vars.CHANNEL }}}}
            steps:
              - run: |
                  set -eu
                  test "$(id -u)" != 0
                  test ! -r /run/runner-token
                  test ! -r ${s3.MINIO_SECRET_ACCESS_KEY.path}
                  test ! -r /run/credentials/batch.service/token
                  test ! -r /run/credentials/direct.service/token
                  test ! -e "$HOME/previous"
                  echo mark > "$HOME/previous"
                  node -e 'process.exit(0)'
        {textwrap.indent(textwrap.dedent(last), "          ")}
        """
            machine.succeed(f"printf %s {shlex.quote(workflow)} > /tmp/site/.forgejo/workflows/ci.yml",
                            "git -C /tmp/site add .",
                            "git -C /tmp/site -c user.name=Test -c user.email=test@example.test commit --allow-empty -m test")
            sha = machine.succeed("git -C /tmp/site rev-parse HEAD").strip()
            # A second push to the same ref cancels the first workflow by default.
            machine.succeed(f'AUTH="{auth}" {inside} git -C /tmp/site --config-env=http.extraHeader=AUTH push {url}/acme/site.git main:refs/heads/job-{sha}')
            runs = f"runs?head_sha={sha}"
            retry(lambda _: bool(api(runs)["workflow_runs"]), timeout_seconds=30)
            return api(runs)["workflow_runs"][0]["id"]

        def finish(run, expected):
            retry(lambda _: api(f"runs/{run}")["status"] in ("success", "failure", "cancelled"), timeout_seconds=45)
            assert api(f"runs/{run}")["status"] == expected

        def events(event="accepted example-id"):
            return machine.succeed("journalctl -b -o cat -u batch.service").count(event)

        # The workflow contains only fingerprints of the random credentials.
        def check_actions(scope, channel):
            secret = "/run/idr-secrets/svc-forge--"
            access = machine.succeed(f"sha256sum < {secret}{scope}").strip()
            publish = machine.succeed(f"sha256sum < {secret}repository").strip()
            check = (f'test "$SCOPE" = {scope} && test "$CHANNEL" = {channel} && '
                     f'test "$(printf %s "$ACCESS" | sha256sum)" = "{access}" && '
                     f'test "$(printf %s "$PUBLISH" | sha256sum)" = "{publish}"')
            finish(push("small", check), "success")
            machine.succeed("journalctl --sync")
            machine.fail(f"journalctl -b -o cat -u forge -u 'direct-job@*.service' | grep -F -f {secret}organization -f {secret}repository >/dev/null")
            return publish

        with subtest("Forgejo serves the completed log and artifact from private S3 after a restart"):
            # Use the v4 protocol directly so the worker needs no external action.
            run = push("small", """
                echo "report-$GITHUB_RUN_ID" > report.txt
                zip -q report.zip report.txt
                service="$GITHUB_SERVER_URL/twirp/github.actions.results.api.v1.ArtifactService"
                header="Authorization: Bearer $ACTIONS_RUNTIME_TOKEN"
                artifact=$(jq -cn --arg run "$GITHUB_RUN_ID" '{name:"report", workflowRunBackendId:$run}')
                upload=$(curl -fsS -H "$header" --json "$artifact" "$service/CreateArtifact" | jq -er .signedUploadUrl)
                curl -fsS -T report.zip "$upload&comp=block&blockid=one"
                curl -fsS -X PUT -d '<BlockList><Latest>one</Latest></BlockList>' "$upload&comp=blocklist"
                curl -fsS -H "$header" --json "$artifact" "$service/FinalizeArtifact"
                echo "uploaded-$GITHUB_RUN_ID"
            """)
            finish(run, "success")
            retry(lambda _: not api("runners"), timeout_seconds=15)
            retry(lambda _: not machine.succeed("systemctl list-units --no-legend --plain 'direct-job@*.service'").strip(), timeout_seconds=15)
            bucket = "http://${s3.MINIO_ENDPOINT}/${s3.MINIO_BUCKET}"
            credentials = "${s3.MINIO_ACCESS_KEY_ID}:$(cat ${s3.MINIO_SECRET_ACCESS_KEY.path})"
            listing = machine.succeed(f'{inside} curl -fsS --aws-sigv4 aws:amz:us-east-1:s3 --user "{credentials}" {bucket}')
            keys = [key.text or "" for key in ET.fromstring(listing).findall(".//{*}Key")]
            assert sorted(key.split("/")[0] for key in keys) == ["actions_artifacts", "actions_log"]
            for key in keys:
                assert machine.succeed(f"{inside} curl -sS -o /dev/null -w '%{{http_code}}' {bucket}/{key}") == "403"
            machine.succeed("systemctl restart forge")
            machine.wait_until_succeeds(applied, timeout=60)
            [artifact] = api(f"runs/{run}/artifacts")
            assert api(f"artifacts/{artifact['id']}/zip", archive=True).strip() == f"report-{run}"
            assert f"uploaded-{run}" in api(f"runs/{run}/logs", archive=True)

        with subtest("The local job builds in its own store and the dispatcher lacks its socket group"):
            gid = machine.succeed("stat -c %g /run/nix-daemons/builds/socket").strip()
            assert gid not in machine.succeed("grep '^Groups:' /proc/$(systemctl show direct -P MainPID)/status").split()
            expression = ('derivation { name = "from-forgejo"; system = builtins.currentSystem; '
                          'builder = "/bin/sh"; args = [ "-c" "echo built > $out" ]; }')
            finish(push("small", "nix build --impure --no-link --expr " + shlex.quote(expression)), "success")
            machine.succeed("grep -Fx built /srv/builds/nix/store/*-from-forgejo")
            machine.fail("ls /nix/store/*-from-forgejo")

        with subtest("Only matching jobs allocate workers, and an allocation in the queue holds its slot"):
            original = check_actions("repository", "staging")
            retry(lambda _: not api("runners"), timeout_seconds=15)
            assert events() == 0
            first = push("large", 'test "$CI_FIXTURE" = fixture-value')
            retry(lambda _: events() == 1, timeout_seconds=30)
            active = "systemctl list-units --no-legend --plain 'batch-job@*.service'"
            worker = machine.succeed(active).split()[0]
            scores = machine.succeed(f"systemd-analyze security --no-pager --threshold=15 batch.service {worker} small-cache.service large-cache.service")
            print([line for line in scores.splitlines() if "exposure level" in line])
            [registration] = api("runners")
            assert registration["ephemeral"]
            second = push("large", "exit 42")
            finish(push("small"), "success")
            retry(lambda _: len(api("runners")) == 1, timeout_seconds=15)
            assert api("runners")[0]["id"] == registration["id"]
            assert events() == 1 and events("started") == 0
            assert all(api(f"runs/{run}")["status"] == "waiting" for run in (first, second))
            machine.succeed("touch /run/allocate")
            retry(lambda _: events("started") == 1, timeout_seconds=15)
            assert api(f"runs/{first}")["status"] == "waiting"
            machine.succeed("touch /run/launch")
            finish(first, "success")
            finish(second, "failure")
            retry(lambda _: not api("runners"), timeout_seconds=15)
            assert events() == 2

        with subtest("Cancelling a queued job retires the executor and its unused registration"):
            machine.succeed("rm /run/allocate")
            cancelled = push("large")
            retry(lambda _: events() == 3, timeout_seconds=30)
            assert machine.succeed(active).strip()
            api(f"runs/{cancelled}/cancel", "POST")
            finish(cancelled, "cancelled")
            retry(lambda _: not api("runners"), timeout_seconds=15)
            retry(lambda _: not machine.succeed(active).strip(), timeout_seconds=15)
            machine.succeed("touch /run/allocate")
            finish(push("large"), "success")
            assert events() == 4 and events("started") == 3

        with subtest("Another runner claims the attempt while the executor is queued"):
            machine.succeed("systemctl stop direct", "rm /run/allocate")
            shared = push("shared")
            retry(lambda _: events() == 5, timeout_seconds=30)
            machine.succeed("systemctl start direct")
            finish(shared, "success")
            retry(lambda _: not api("runners"), timeout_seconds=15)
            retry(lambda _: not machine.succeed(active).strip(), timeout_seconds=15)
            assert events() == 5 and events("started") == 3

        with subtest("Dispatcher recovery retires only its old registration and retries the waiting attempt"):
            pending = push("large")
            retry(lambda _: events() == 6, timeout_seconds=30)
            [old] = api("runners")
            machine.succeed("systemctl kill --signal=KILL --kill-whom=main batch.service")
            retry(lambda _: events() == 7, timeout_seconds=30)
            [replacement] = api("runners")
            assert old["uuid"] != replacement["uuid"]
            machine.succeed("touch /run/allocate")
            finish(pending, "success")
            retry(lambda _: not api("runners"), timeout_seconds=15)

        with subtest("An unclaimed job yields to waiting work and retries before later arrivals"):
            machine.succeed("rm /run/launch")
            before = events("started")
            blocked = push("large")
            retry(lambda _: events("started") > before, timeout_seconds=30)
            [initial] = api("runners")
            delayed = push("large")
            machine.succeed("rm /run/allocate", "touch /run/no-task")
            retry(lambda _: events("exit 2") == 1, timeout_seconds=30)
            machine.succeed("rm /run/no-task", "touch /run/allocate")
            retry(lambda _: events("started") == before + 2, timeout_seconds=30)
            [queued] = api("runners")
            assert queued["name"] != initial["name"]
            # Keep the slot occupied past the ten-second retry delay.
            machine.succeed("sleep 11")
            later = push("large")

            # Cancel the started allocation before its runner can claim it.
            assert api(f"runs/{delayed}")["status"] == "waiting"
            api(f"runs/{delayed}/cancel", "POST")
            finish(delayed, "cancelled")
            retry(lambda _: events("started") == before + 3, timeout_seconds=30)
            [retried] = api("runners")
            assert retried["name"] == initial["name"] and retried["uuid"] != initial["uuid"]
            machine.succeed("touch /run/launch")
            finish(blocked, "success")
            finish(later, "success")
            retry(lambda _: not api("runners"), timeout_seconds=15)
            retry(lambda _: not machine.succeed(active).strip(), timeout_seconds=15)

        with subtest("Replacement workers restore their own pool's cache after both servers restart"):
            machine.fail("cmp -s ${caches.small.secret.path} ${caches.large.secret.path}")
            saved = {}
            for label, port in ${builtins.toJSON (lib.mapAttrs (_: cache: cache.port) caches)}.items():
                assert not machine.succeed(f"ss -Hltn 'sport = :{port}'")
                saved[label] = push(label, r"""
                    cache="''${ACTIONS_CACHE_URL}_apis/artifactcache"
                    test "$(curl -fsS -o /dev/null -w '%{http_code}' "$cache/cache?keys=build&version=v1")" = 204
                    id=$(curl -fsS --json '{"key":"build","version":"v1"}' "$cache/caches" | jq -er .cacheId)
                    size=''${#GITHUB_RUN_ID}
                    curl -fsS -X PATCH -H "Content-Range: bytes 0-$((size-1))/*" --data-binary "$GITHUB_RUN_ID" "$cache/caches/$id"
                    curl -fsS --json "{\"size\":$size}" "$cache/caches/$id"
                """)
                finish(saved[label], "success")
            retry(lambda _: not api("runners"), timeout_seconds=15)
            retry(lambda _: not machine.succeed("systemctl list-units --no-legend --plain '*-job@*.service'").strip(), timeout_seconds=15)
            machine.succeed("systemctl restart small-cache large-cache")
            for label, run in saved.items():
                finish(push(label, f"""
                    archive=$(curl -fsS "''${{ACTIONS_CACHE_URL}}_apis/artifactcache/cache?keys=build&version=v1" | jq -er .archiveLocation)
                    test "$(curl -fsS "$archive")" = "{run}"
                """), "success")
            machine.fail("journalctl -b -o cat | grep -F -f ${caches.small.secret.path} -f ${caches.large.secret.path} >/dev/null")

        with subtest("Rotate Actions credentials and withdraw repository overrides"):
            api("variables/MANUAL", "POST", {"value": "untouched"})
            machine.succeed("/run/booted-system/specialisation/rotated/bin/switch-to-configuration test")
            machine.wait_until_succeeds(applied, timeout=60)
            assert api("variables/MANUAL")["data"] == "untouched"
            assert check_actions("organization", "production") != original
      '';
    };
  };
}
