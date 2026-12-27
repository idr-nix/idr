top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
    lokiId = "10c100000001";
    s3Id = "b2b2b2b2b2b2";
    port = 3100;
  in {
    checks.loki-replicas = pkgs.testers.runNixOSTest ({meshFixture, ...}: {
      imports = [
        (lib.modules.importApply ../../mesh/checks/fixture.nix {
          inherit top;
          gamma = true;
        })
      ];
      name = "loki-replicas";
      defaults.imports = [top.self.modules.nixos.telemetry];
      nodes = lib.mkMerge [
        (lib.genAttrs ["alpha" "beta" "gamma"] (_: {
          environment.systemPackages = [top.self.packages.${system}.idr-loki];
          system.services.loki = {config, ...}: let
            s3 = {
              endpoint = "${s3Id}.mesh:7070";
              region = "us-east-1";
              insecure = true;
              s3forcepathstyle = true;
              access_key_id = "public-test-access";
              secret_access_key = config.idr.secrets.s3;
            };
            psk = meshFixture.secret "psk";
          in {
            imports = [top.self.modules.service.loki];
            idr.secrets.s3.exec = "printf %s public-test-secret";
            idr.mesh = {
              id = lokiId;
              peers = {
                ${s3Id} = {inherit psk;};
                ${meshFixture.instances.alpha.id} = {
                  inherit psk;
                  inbound.http = {
                    proto = "tcp";
                    inherit port;
                  };
                };
              };
            };
            configData."runtime.json".text = builtins.toJSON {
              overrides.replicas.deletion_mode = "filter-and-delete";
            };
            idr.loki = {
              inherit port;
              replicas = {
                enable = true;
                inherit psk;
              };
              settings = {
                ingester.lifecycler = {
                  heartbeat_period = "3s";
                  ring.heartbeat_timeout = "15s";
                };
                runtime_config.file = config.configData."runtime.json".path;
                # Loki carries out a request a minute after this period.
                compactor = {
                  compaction_interval = "10s";
                  delete_request_cancel_period = "20s";
                };
                schema_config.configs = [
                  {
                    from = "2020-01-01";
                    store = "tsdb";
                    object_store = "s3";
                    schema = "v13";
                    index = {
                      prefix = "index_";
                      period = "24h";
                    };
                  }
                ];
                storage_config.aws = s3 // {bucketnames = "logs";};
                ruler = {
                  enable_api = true;
                  storage = {
                    type = "s3";
                    s3 = s3 // {bucketnames = "rules";};
                  };
                };
              };
            };
          };
          specialisation.rolling.configuration.system.services.loki.idr.loki.settings.server.log_level = "warn";
        }))
        {
          alpha.system.services = {
            app.idr.mesh.peers.${lokiId}.psk = meshFixture.secret "psk";
            s3 = lib.modules.importApply ../../testing/s3.nix {
              inherit top;
              meshId = s3Id;
              psk = meshFixture.secret "psk";
              buckets = ["logs" "rules"];
              clients = [lokiId];
            };
          };
        }
      ];

      testScript =
        meshFixture.script
        + ''
          import shlex
          import time
          from datetime import timedelta

          setup_mesh()
          hostname = "${lokiId}.mesh"
          client = "curl --noproxy '*' --globoff --fail --silent --show-error --connect-timeout 2 --max-time 5"
          http = client + " -H 'X-Scope-OrgID: replicas'"

          def api(path, options="", host=hostname):
              return inside(f"{http} {options} http://{host}:${toString port}{path}")

          def ready_addresses():
              raw = alpha.succeed(inside(f"getent ahostsv6 {hostname}"))
              return {line.split()[0] for line in raw.splitlines()}

          def replica_address(machine):
              command = inside("ip -j -6 address show dev idr-mesh scope global", "loki")
              addresses = json.loads(machine.succeed(command))[0]["addr_info"]
              return f'[{addresses[0]["local"]}]'

          def metric(sample):
              return inside(f"{client} http://127.0.0.1:3101/metrics", "loki") + f" | grep -Fx {shlex.quote(sample)}"

          def ingesters(count):
              return metric(f'loki_ring_members{{name="ingester",state="ACTIVE"}} {count}')

          def push(line, host=hostname):
              payload = json.dumps({"streams": [{"stream": {"job": "replicas"}, "values": [[str(time.time_ns()), line]]}]})
              alpha.succeed(api("/loki/api/v1/push", "-H 'Content-Type: application/json' --data-binary " + shlex.quote(payload), host))

          def found(line, host=hostname):
              expression = '{job="replicas"} |= ' + json.dumps(line)
              response = alpha.succeed(api("/loki/api/v1/query_range", "--get --data-urlencode " + shlex.quote("query=" + expression), host))
              return any(value[1] == line for stream in json.loads(response)["data"]["result"] for value in stream["values"])

          # A line carries the time of the test's host, which a VM's clock may
          # not have reached yet.
          def query(line, host=hostname):
              retry(lambda _: found(line, host), timeout=timedelta(seconds=15))

          with subtest("three replicas form their rings, each with its local querier, on a cold boot"):
              for machine in members.values():
                  machine.wait_until_succeeds("systemctl is-active loki.service", timeout=80)
                  wait_registered(machine, "loki")
                  for ring in ("ingester", "compactor", "ruler"):
                      machine.wait_until_succeeds(metric(f'loki_ring_members{{name="{ring}",state="ACTIVE"}} 3'), timeout=30)
                  machine.wait_until_succeeds(
                      inside(f"{client} http://127.0.0.1:3101/metrics", "loki")
                      + " | awk '/^loki_query_frontend_connected_clients / && $2 > 0 {found=1} END {exit !found}'",
                      timeout=20,
                  )
              alpha.wait_until_succeeds(inside(f"getent ahostsv6 {hostname}") + " | awk '{print $1}' | sort -u | wc -l | grep -Fx 3", timeout=30)
              endpoints = {name: replica_address(machine) for name, machine in members.items()}

          with subtest("replicas share log data, the TSDB index and ruler groups"):
              push("written through alpha", endpoints["alpha"])
              push("leaked token", endpoints["alpha"])
              query("written through alpha", endpoints["beta"])
              for machine in members.values():
                  machine.wait_until_succeeds(metric('loki_ingester_streams_created_total{tenant="replicas"} 1'), timeout=20)
              rule = 'name: fixture\nrules:\n- alert: LokiReplicas\n  expr: \'sum(count_over_time({job="replicas"}[5m])) > 0\'\n'
              alpha.succeed(api("/loki/api/v1/rules/proof", "-H 'Content-Type: application/yaml' --data-binary " + shlex.quote(rule), endpoints["alpha"]))
              assert "LokiReplicas" in alpha.succeed(api("/loki/api/v1/rules/proof", host=endpoints["gamma"]))
              alpha.succeed("systemctl stop loki.service", timeout=60)
              beta.wait_until_succeeds(ingesters(2), timeout=20)
              query("written through alpha", endpoints["gamma"])
              push("written with alpha stopped", endpoints["beta"])
              query("written with alpha stopped", endpoints["gamma"])
              alpha.succeed("test -n \"$(find -L /var/lib/s3/buckets/logs/replicas -type f -print -quit)\"")
              alpha.succeed("test -n \"$(find -L /var/lib/s3/buckets/logs/index -name '*.tsdb.gz' -print -quit)\"")
              alpha.succeed("systemctl start loki.service", timeout=60)
              beta.wait_until_succeeds(ingesters(3), timeout=25)

          with subtest("a rolling deployment keeps writes and queries working"):
              invocation = "systemctl show --property=InvocationID --value loki.service"
              before = {name: machine.succeed(invocation) for name, machine in members.items()}
              for machine in members.values():
                  machine.succeed(
                      "systemd-run --unit=loki-switch --property=RemainAfterExit=yes "
                      "/run/booted-system/specialisation/rolling/bin/switch-to-configuration test"
                  )
              deadline = time.monotonic() + 215
              sample = 0
              while True:
                  sample += 1
                  line = f"written during rollout {sample}"
                  assert len(ready_addresses()) >= 2
                  push(line)
                  query(line)
                  states = [machine.succeed("systemctl show -p SubState --value loki-switch.service").strip() for machine in members.values()]
                  assert "failed" not in states
                  if states == ["exited"] * 3:
                      break
                  assert time.monotonic() < deadline, states
                  time.sleep(2)
              assert sample > 1
              for name, machine in members.items():
                  assert machine.succeed(invocation) != before[name]
                  machine.succeed("jq -e '.server.log_level == \"warn\"' /run/loki-loki/config.json")
              query("written with alpha stopped")

          with subtest("a deletion request goes to every replica, and so does its cancellation"):
              instance = json.loads(gamma.succeed(inside("cat /run/idr-mesh/host/instance.json", "loki")))["state"]
              end = int(alpha.succeed("date +%s"))

              def deletion(command, selector, tenant="replicas"):
                  selector = shlex.quote('{job="replicas"} |= ' + json.dumps(selector))
                  return f"idr-loki loki {command} {selector} --tenant {tenant} --start {end - 3600} --end {end} 2>&1"

              refused = alpha.fail(deletion("delete", "written", tenant="other"))
              assert "deletion API is off" in refused, refused
              alpha.fail(deletion("delete", "written", tenant="replicas:other"))
              accepted = alpha.succeed(deletion("delete", "written"))
              assert accepted.count("accepted") == 3, accepted
              cancelled = beta.succeed(deletion("cancel-deletion", "written"))
              assert cancelled.count("cancelled") == 3, cancelled
              left = alpha.succeed("idr-loki loki deletions --tenant replicas")
              assert "has no deletion requests" in left, left

          with subtest("replicas forget an unreachable ingester and keep serving logs"):
              alpha.wait_until_succeeds(ingesters(3), timeout=30)
              gamma.block()
              ring = api("/ring", "-H 'Accept: application/json'", endpoints["alpha"])
              alpha.wait_until_succeeds(ring + " | jq -e '.shards | length == 2'", timeout=40)
              push("written without gamma", endpoints["alpha"])
              query("written without gamma", endpoints["beta"])
              partial = alpha.fail(deletion("delete", "leaked"))
              assert partial.count("accepted") == 2 and f"{instance}: unreachable" in partial, partial

          with subtest("a replica starts in isolation and the forgotten ingester rejoins"):
              previous = alpha.succeed(invocation).strip()
              beta.block()
              alpha.succeed("systemctl kill --signal=KILL loki.service")
              alpha.wait_until_succeeds(f"test $({invocation}) != {previous} && systemctl is-active loki.service", timeout=90)
              for machine in (beta, gamma):
                  machine.unblock()
              alpha.wait_until_succeeds(ingesters(3), timeout=60)
              gamma.wait_until_succeeds(ingesters(3), timeout=60)
              query("written without gamma", endpoints["gamma"])
              query("written with alpha stopped", endpoints["alpha"])

          with subtest("the request sent again completes, and a replica deletes the lines"):
              completed = alpha.succeed(deletion("delete", "leaked"))
              assert completed.count("has it") == 2 and completed.count("accepted") == 1, completed
              alpha.wait_until_succeeds("idr-loki loki deletions --tenant replicas | grep -F processed", timeout=90)
              deleted = inside(f"{client} http://127.0.0.1:3101/metrics", "loki") + """ | grep -E '^loki_compactor_deleted_lines[{]user="replicas"[}] [1-9]'"""
              assert any(machine.execute(deleted)[0] == 0 for machine in members.values())
              assert not found("leaked token", endpoints["alpha"])
        '';
    });
  };
}
