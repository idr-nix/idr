top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.forgejo-runner-webhook = pkgs.testers.runNixOSTest ({nodes, ...}: let
      url = "http://127.0.0.1:3000/";
      port = 9700;
      metrics = nodes.machine.system.services.pool.idr.telemetry.metrics.dispatch.file;
    in {
      name = "forgejo-runner-webhook";
      nodes.machine = {
        imports = with top.self.modules.nixos; [sops secrets systemd mesh];
        _module.args.inputs = top.inputs;
        virtualisation.memorySize = 2048;
        environment.systemPackages = [pkgs.git];
        idr.network.namespaces.ci = {};
        system.services.forge = {
          imports = [top.self.modules.service.forgejo];
          idr.network.join = "ci";
          idr.forgejo = {
            settings.webhook.ALLOWED_HOST_LIST = "127.0.0.1";
            organizations.acme.repositories.site.settings.has_actions = true;
          };
        };
        system.services.pool = {config, ...}: {
          imports = [top.self.modules.service.forgejo-runner];
          idr.network.join = "ci";
          systemd.service.unitConfig.ConditionPathExists = "/run/api-token";
          idr.secrets.hook.template = "fixture-key";
          idr.secrets.previous.template = "retiring-key";
          idr.forgejo-runner = {
            inherit url;
            scope.repository = "acme/site";
            token = {
              path = "/run/api-token";
              group = "root";
              restartTarget = "api-token-restart.target";
              reloadTarget = "api-token-reload.target";
            };
            settings.runner.labels = ["linux:host"];
            webhook = {
              inherit port;
              address = "127.0.0.1";
              secrets = [config.idr.secrets.hook config.idr.secrets.previous];
              idleInterval = 45;
            };
            executor = {
              argv,
              onAccepted,
              ...
            }: [
              (toString (pkgs.writers.writeNu "wait-for-allocation" ''
                ^${onAccepted} fixture
                while not ("/run/allocate" | path exists) { sleep 100ms }
                let command = ${builtins.toJSON argv}
                exec $command.0 ...($command | skip 1)
              ''))
            ];
          };
        };
      };
      testScript = ''
        import hmac, json, shlex, time
        from datetime import timedelta

        machine.start()
        machine.wait_for_unit("forge.service")
        machine.wait_until_succeeds("grep -q '^idr_forgejo_apply_failing 0' /run/forgejo-forge/apply.prom", timeout=timedelta(seconds=90))
        machine.succeed("install -m 0400 /var/lib/private/forgejo-forge/admin.token /run/api-token",
                        "systemctl start pool",
                        "git init -b main /tmp/site",
                        "mkdir -p /tmp/site/.forgejo/workflows")
        inside = 'nsenter --target "$(systemctl show -P MainPID forge.service)" --net --'
        auth = "Authorization: token $(cat /run/api-token)"
        hook = "http://127.0.0.1:${toString port}/webhook"
        repo = "${url}api/v1/repos/acme/site"
        machine.wait_until_succeeds("grep -Eq '^idr_forgejo_runner_last_success_seconds [1-9]' ${metrics}", timeout=timedelta(seconds=30))

        def counters():
            return {key.removeprefix("idr_forgejo_runner_"): float(value)
                    for key, value in (line.split() for line in machine.succeed("cat ${metrics}").splitlines())}

        def api(path, method="GET", data=None):
            body = "" if data is None else " --json " + shlex.quote(json.dumps(data))
            result = machine.succeed(f'echo "{auth}" | {inside} curl -fsS -X {method} -H @-{body} {repo}/{path}')
            return json.loads(result) if result else None

        def send(status="waiting", key=b"fixture-key", count=1, label="linux"):
            body = json.dumps({"action": "new_job_attempt", "run": {"repository": {"full_name": "acme/site"}},
                               "job": {"id": 123, "handle": "fixture", "status": status, "runs_on": [label]}})
            signature = hmac.digest(key, body.encode(), "sha256").hex()
            return machine.succeed(
                f"{inside} curl -sS --parallel -H 'X-Forgejo-Signature: {signature}' "
                f"-H 'X-Forgejo-Event-Type: workflow_job_{status}' -H 'X-Forgejo-Event: workflow_job_{status}' "
                f"--json {shlex.quote(body)} -w '%{{http_code}} ' " + " ".join(["-o /dev/null " + hook] * count)
            ).split()

        def push(jobs=1):
            step = {"runs-on": "linux", "steps": [{"run": "test ! -r /run/credentials/pool.service/webhook-0 && git --version"}]}
            workflow = json.dumps({"on": "push", "jobs": {f"build{i}": step for i in range(jobs)}})
            machine.succeed(f"printf %s {shlex.quote(workflow)} > /tmp/site/.forgejo/workflows/ci.yml",
                            "git -C /tmp/site add .",
                            "git -C /tmp/site -c user.name=Test -c user.email=test@example.test commit --allow-empty -m test",
                            f'AUTH="{auth}" {inside} git -C /tmp/site --config-env=http.extraHeader=AUTH push ${url}acme/site.git main')
            sha = machine.succeed("git -C /tmp/site rev-parse HEAD").strip()
            runs = f"actions/runs?head_sha={sha}"
            retry(lambda _: bool(api(runs)["workflow_runs"]), timeout=timedelta(seconds=20))
            return api(runs)["workflow_runs"][0]["id"]

        with subtest("Idle dispatch ignores invalid signatures and unrelated events"):
            score = machine.succeed("systemd-analyze security --no-pager --threshold=15 pool.service")
            print(score.splitlines()[-1])
            before = counters()
            assert send(key=b"wrong") == ["403"]
            assert send(status="success") == ["204"]
            assert send(label="other") == ["204"]
            time.sleep(6)
            assert counters()["polls_total"] == before["polls_total"]

        with subtest("A burst wakes a bounded number of queue checks and never supplies work"):
            assert send(key=b"retiring-key", count=16) == ["204"] * 16
            retry(lambda _: counters()["webhooks_total"] == 16, timeout=timedelta(seconds=10))
            burst = counters()
            assert 0 < burst["polls_total"] - before["polls_total"] < 16, burst
            assert burst["submitted_total"] == 0 and not api("actions/runners")
            print(before, burst)

        with subtest("Forgejo notifications wake the dispatcher and cancel a queued allocation"):
            registered = api("hooks", "POST", {
                "type": "forgejo", "active": True, "events": ["workflow_job_waiting", "workflow_job_cancelled"],
                "config": {"url": hook, "content_type": "json", "secret": "fixture-key"},
            })
            pending = push()
            retry(lambda _: counters()["queued"] == 1, timeout=timedelta(seconds=20))
            assert counters()["webhooks_total"] > burst["webhooks_total"]
            assert api(f"actions/runs/{pending}")["status"] == "waiting"
            accepted = counters()["webhooks_total"]
            api(f"actions/runs/{pending}/cancel", "POST")
            retry(lambda _: counters()["webhooks_total"] > accepted and not api("actions/runners"), timeout=timedelta(seconds=20))

        with subtest("A free slot takes the next waiting job"):
            run = push(2)
            retry(lambda _: counters()["queued"] == 1, timeout=timedelta(seconds=20))
            machine.succeed("touch /run/allocate")
            retry(lambda _: api(f"actions/runs/{run}")["status"] == "success", timeout=timedelta(seconds=30))
            retry(lambda _: counters()["occupied"] == 0, timeout=timedelta(seconds=15))
            assert counters()["submitted_total"] == 3

        with subtest("An undelivered event is recovered by the idle queue check"):
            api(f"hooks/{registered['id']}", "DELETE")
            before = counters()
            missed = push()
            assert api(f"actions/runs/{missed}")["status"] == "waiting"
            retry(lambda _: api(f"actions/runs/{missed}")["status"] == "success", timeout=timedelta(seconds=75))
            after = counters()
            assert after["webhooks_total"] == before["webhooks_total"]
            assert after["polls_total"] > before["polls_total"]
      '';
    });
  };
}
