top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    endpoint = "http://127.0.0.1:3000";
  in {
    checks.renovate = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: {
      name = "renovate";
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      defaults = {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        # Forgejo is in a separate namespace. Its absence on the mesh
        # exercises the failed scan while the elected workload stays up.
        systemd.tmpfiles.rules = ["f /run/mesh-test-secrets/bot-token 0400 root root - public-test-token"];
        system.services.bot = {
          imports = [top.self.modules.service.renovate];
          idr.mesh.id = "888888888888";
          idr.renovate.settings = {
            inherit endpoint;
            repositories = ["updatebot/site"];
            token = meshFixture.secret "bot-token";
          };
        };
      };
      nodes.alpha = {pkgs, ...}: {
        virtualisation.memorySize = lib.mkForce 3072;
        environment.systemPackages = [pkgs.git pkgs.jq];
        idr.network.namespaces.ci = {};
        system.services.forge = {
          imports = [top.self.modules.service.forgejo];
          idr.network.join = "ci";
          idr.forgejo.users.updatebot = {
            settings.email = "updatebot@example.test";
            password.exec = "cat /proc/sys/kernel/random/uuid";
            repositories = {
              site.settings.private = true;
              library.settings.private = false;
              widget.settings.private = false;
            };
          };
        };
        system.services.deps = {
          imports = [top.self.modules.service.renovate];
          idr.network.join = "ci";
          systemd.service.unitConfig.ConditionPathExists = "/run/renovate-token";
          idr.renovate.settings = {
            platform = "forgejo";
            inherit endpoint;
            repositories = ["updatebot/site"];
            gitAuthor = "Renovate <updatebot@example.test>";
            token = {
              path = "/run/renovate-token";
              group = "root";
              restartTarget = "renovate-token-restart.target";
              reloadTarget = "renovate-token-reload.target";
            };
            hostRules = [
              {
                matchHost = "${endpoint}/";
                allowInternal = true;
              }
            ];
          };
        };

        # Keep both the package registry and the PR target inside the VM.
        environment.etc."project-renovate.json".text = builtins.toJSON {
          automerge = true;
          ignoreTests = true;
          customManagers = [
            {
              customType = "regex";
              managerFilePatterns = ["/^pins[.]txt$/"];
              matchStrings = ["(?<depName>updatebot/[a-z]+)=(?<currentValue>[0-9.]+)"];
              datasourceTemplate = "forgejo-tags";
              registryUrlTemplate = endpoint;
              versioningTemplate = "semver";
            }
          ];
        };
      };
      testScript = ''
        import json, shlex
        from datetime import timedelta

        machine = alpha
        machine.start()
        machine.wait_for_unit("deps.timer")
        machine.wait_until_succeeds("grep -q '^idr_forgejo_apply_failing 0' /run/forgejo-forge/apply.prom", timeout=timedelta(seconds=90))
        inside = 'nsenter --target "$(systemctl show forge.service --property=MainPID --value)" --net --'
        auth = "Authorization: token $(cat /var/lib/private/forgejo-forge/admin.token)"
        endpoint = "${endpoint}"
        tokens = "admin/users/updatebot/tokens"
        site = "repos/updatebot/site"

        def api(path, flags=""):
            return f'echo "{auth}" | {inside} curl -fsS -H @- {flags} "{endpoint}/api/v1/{path}"'

        def issue(name):
            payload = {"name": name, "scopes": ["read:user", "read:organization", "write:repository", "write:issue"]}
            command = api(tokens, "-H 'Content-Type: application/json' -d " + shlex.quote(json.dumps(payload)))
            machine.succeed(f"umask 077; {command} | jq -er .sha1 > /run/next-token",
                            "mv -f /run/next-token /run/renovate-token")

        def push(repo, refs):
            machine.succeed(f'AUTH="{auth}" {inside} git -C /tmp/work --config-env=http.extraHeader=AUTH push {endpoint}/updatebot/{repo}.git {refs}')

        def update(dependency):
            machine.succeed(f"echo updatebot/{dependency}=1.0.0 >> /tmp/work/pins.txt",
                            "git -C /tmp/work add .", "git -C /tmp/work commit -m dependency")
            push("site", "main")
            machine.succeed("systemctl start deps.service", timeout=timedelta(seconds=120))
            machine.succeed("journalctl --sync")
            machine.fail("journalctl -b -u deps.service -o cat | grep -Fqf /run/renovate-token")
            pulls = json.loads(machine.succeed(api(f"{site}/pulls?state=all")))
            for pr in pulls:
                assert pr["state"] == "open" and pr["user"]["login"] == "updatebot"
            [pr] = [p for p in pulls if f"updatebot/{dependency}" in p["title"]]
            assert "1.1.0" in pr["body"]
            def pins(ref):
                return machine.succeed(api(f"{site}/raw/pins.txt?ref={ref}")).splitlines()
            assert f"updatebot/{dependency}=1.1.0" in pins(pr["head"]["sha"])
            assert f"updatebot/{dependency}=1.0.0" in pins("main")
            return {p["number"] for p in pulls}

        with subtest("The scheduled service proposes a real Forgejo tag update for review"):
            security = machine.succeed("systemd-analyze security --no-pager --threshold=15 deps.service")
            print(security.splitlines()[-1])
            assert machine.succeed("systemctl show -P DynamicUser deps.service").strip() == "yes"
            machine.succeed("git init -b main /tmp/work",
                            "git -C /tmp/work config user.name Test",
                            "git -C /tmp/work config user.email test@example.test",
                            "git -C /tmp/work commit --allow-empty -m base",
                            "git -C /tmp/work tag 1.0.0",
                            "git -C /tmp/work commit --allow-empty -m release",
                            "git -C /tmp/work tag 1.1.0")
            for repo in ("library", "widget"):
                push(repo, "main --tags")
            machine.succeed("cp /etc/project-renovate.json /tmp/work/renovate.json")
            issue("first")
            previous = update("library")
            assert len(previous) == 1

        with subtest("Revoking the old token and replacing its file allows another update"):
            machine.succeed(api(f"{tokens}/first", "-X DELETE"))
            old = "Authorization: token $(cat /run/renovate-token)"
            status = machine.succeed(f'echo "{old}" | {inside} curl -sS -o /dev/null -w "%{{http_code}}" -H @- {endpoint}/api/v1/user')
            assert status.strip() == "401"
            issue("second")
            current = update("widget")
            assert previous < current and len(current) == 2

        with subtest("Only the elected instance runs scans and remains ready after a failed one"):
            metrics = "${nodes.alpha.system.services.bot.idr.telemetry.metrics.renovate.file}"
            alpha.wait_for_unit("bot.timer")
            assert alpha.succeed("systemctl show bot.timer -P Triggers").strip() == "bot-scan.service"
            alpha.wait_until_succeeds("systemctl is-failed --quiet bot-scan.service")
            alpha.succeed(f"grep -qx 'idr_renovate_last_failed 1' {metrics}",
                          "idr-mesh status | jq -e '.workloads.bot | .active and .ready'",
                          "systemd-analyze security --no-pager --threshold=15 bot-scan.service")
            beta.start()
            beta.wait_for_unit("idr-mesh-netns@bot.service")
            beta.fail("systemctl is-active bot.timer")
            beta.succeed("systemctl start bot-scan.service",
                         "systemctl show bot-scan.service -P ConditionResult | grep -qx no")
            beta.fail(f"test -e {metrics}")
            alpha.succeed("systemctl stop idr-mesh-netns@bot.service")
            alpha.fail("systemctl is-active bot.timer")
            beta.wait_until_succeeds(f"grep -qx 'idr_renovate_last_failed 1' {metrics}")
            beta.succeed("systemctl is-active bot.timer")
      '';
    });
  };
}
