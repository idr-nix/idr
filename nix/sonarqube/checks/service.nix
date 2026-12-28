top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.sonarqube = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      postgresqlFixture,
      sonarFixture,
      ...
    }: let
      scanner = lib.getExe pkgs.pkgsLinux.sonar-scanner-cli;
      builders = "770a00000002";
      url = nodes.alpha.system.services.builders.idr.sonarqube-scanner.builders.url;
      secrets = nodes.beta.system.services.quality.idr.secrets;
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "sonarqube";
      defaults.virtualisation.cores = lib.mkForce 4;
      nodes =
        {
          alpha.system.services.builders = {
            imports = [
              postgresqlFixture.client
              nodes.beta.system.services.quality.idr.sonarqube.scanners.builders.module
            ];
            idr.mesh.id = builders;
          };
        }
        // lib.genAttrs ["beta" "gamma"] (_: {
          imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
          specialisation.promoted.configuration.system.services.quality.idr.secrets.admin.sopsFile =
            lib.mkForce ./promoted.enc.json;
          system.services.quality = {config, ...}: {
            idr.secrets.admin = {
              # Synthetic SOPS generations use the mesh test fixture's public key.
              sopsFile = ./generated.enc.json;
              format = "json";
              key = "admin";
              generate.script = ''
                value=$(openssl rand -hex 32)
                printf 'Aa1!%s' "$value" > "$out"
              '';
            };
            idr.sonarqube = {
              adminPassword = config.idr.secrets.admin;
              scanners.builders = {
                meshId = builders;
                inherit (postgresqlFixture) psk;
              };
              provision.qualityGates.Size.conditions = [
                {
                  metric = "ncloc";
                  op = "GT";
                  error = "2";
                }
              ];
            };
          };
        });
      testScript =
        meshFixture.script
        + sonarFixture.script
        + ''
          from datetime import timedelta

          current = "${secrets.admin.path}"
          prepared = current + "-next"
          previous = "/run/idr-secrets/${secrets.admin.source.identity}-previous"
          admin_file = current

          def digest(machine, path):
              return machine.succeed(f"sha256sum {path}").split()[0]

          def valid(path):
              return inside(f'curl -fsS --user "admin:$(cat {path})" http://[::1]:9000/api/authentication/validate', "quality")

          def promote(machine):
              invocation = "systemctl show quality.service -P InvocationID"
              before = machine.succeed(invocation).strip()
              machine.succeed("/run/booted-system/specialisation/promoted/bin/switch-to-configuration test")
              assert digest(machine, current) == new and digest(machine, previous) == old
              machine.wait_until_succeeds(valid(current) + " | jq -e .valid", timeout=timedelta(minutes=1))
              assert not json.loads(machine.succeed(valid(previous)))["valid"]
              assert before and machine.succeed(invocation).strip() == before
              machine.wait_until_succeeds(
                  'journalctl -b "_SYSTEMD_INVOCATION_ID=$(systemctl show quality-provision.service -P InvocationID)" '
                  '| grep -F "SonarQube resources reconciled"', timeout=timedelta(minutes=1))

          def active():
              return [m for m in (beta, gamma) if m.execute("systemctl is-active --quiet quality.service")[0] == 0]

          def scan(source):
              ready = f"curl -fsS -H 'Authorization: Bearer {token}' ${url}/api/v2/analysis/version"
              alpha.wait_until_succeeds(inside(ready, "builders"), timeout=timedelta(minutes=1))
              command = (
                  "cd /tmp && mkdir -p src && "
                  f"printf '%s' {shlex.quote(source)} >src/answer.py && "
                  f"SONAR_USER_HOME=/tmp/sonar SONAR_TOKEN={shlex.quote(token)} SONAR_HOST_URL='${url}' ${scanner} "
                  "-Dsonar.projectKey=checkout -Dsonar.sources=src "
                  "-Dsonar.scanner.skipJreProvisioning=true -Dsonar.scanner.skipSystemTruststore=true "
                  "-Dsonar.qualitygate.wait=true"
              )
              return inside("sh -ec " + shlex.quote(command), "builders")

          gate = "/api/qualitygates/project_status?projectKey=checkout"
          history = "/api/project_analyses/search?project=checkout"
          with subtest("only the elected server connects to PostgreSQL and provisions the project"):
              start_all()
              alpha.wait_for_unit("idr-etcd-rbac-main.service")
              alpha.wait_for_unit("builders.service")
              retry(lambda _: len(active()) == 1, timeout=timedelta(minutes=6))
              owner, = active()
              standby = gamma if owner == beta else beta
              standby.fail("systemctl is-active idr-mesh-active@quality.target")
              owner.wait_until_succeeds(admin_command("/api/qualitygates/get_by_project?project=checkout")
                                        + """ | jq -e '.qualityGate.name == "Size"'""", timeout=timedelta(minutes=1))
              project = api(owner, "/api/components/show?component=checkout")["component"]
              assert project["visibility"] == "private"
              token = api(owner, "/api/user_tokens/generate", name="scanner", type="PROJECT_ANALYSIS_TOKEN",
                          projectKey="checkout")["token"]

          with subtest("a CI job submits a passing report with a project token"):
              source = "def answer():\n    return 42\n"
              alpha.succeed(scan(source))
              assert api(owner, gate)["projectStatus"]["status"] == "OK"
              report = api(owner, history)["analyses"][0]["key"]
              owner.wait_until_succeeds("grep -E '^sonarqube_health_web_status 1([.]0)?$' /run/sonarqube-quality-metrics/sonarqube.prom", timeout=timedelta(minutes=1))

          with subtest("only the active candidate promotes the prepared password without restarting"):
              old = digest(owner, current)
              new = digest(owner, prepared)
              assert old != new
              assert not json.loads(owner.succeed(valid(prepared)))["valid"]
              promote(owner)
              assert api(owner, history)["analyses"][0]["key"] == report

          with subtest("the older candidate takes over without reverting the password or losing the report"):
              api(owner, "/api/qualitygates/select", projectKey="checkout", gateName="Sonar way")
              selected = "/api/qualitygates/get_by_project?project=checkout"
              assert api(owner, selected)["qualityGate"]["name"] == "Sonar way"
              owner.crash()
              standby.wait_until_succeeds("systemctl is-active --quiet quality.service", timeout=timedelta(minutes=5))
              assert digest(standby, current) == old and digest(standby, prepared) == new
              admin_file = prepared
              standby.wait_until_succeeds(admin_command(selected) + """ | jq -e '.qualityGate.name == "Size"'""",
                                          timeout=timedelta(minutes=1))
              assert not json.loads(standby.succeed(valid(current)))["valid"]
              assert api(standby, history)["analyses"][0]["key"] == report

          with subtest("the original scanner token submits the next analysis and fails its restored gate"):
              alpha.fail(scan(source + "\ndef more():\n    return answer() + 1\n"))
              status = api(standby, gate)["projectStatus"]
              assert status["status"] == "ERROR", status
              assert any(c["metricKey"] == "ncloc" and c["status"] == "ERROR" for c in status["conditions"])
              assert api(standby, history)["analyses"][1]["key"] == report

          with subtest("the returning role catches up without changing the live credential"):
              promote(standby)
              admin_file = current
              assert api(standby, history)["analyses"][1]["key"] == report
        '';
    });
  };
}
