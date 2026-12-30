top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.mimir-replicas = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      mimirId = "cccccccccccc";
      s3Id = "5e5e00000001";
      cache = nodes.alpha.system.services.cache.idr;
      appId = meshFixture.instances.alpha.id;
      psk = meshFixture.secret "psk";
      bucket = "mimir-blocks";
    in {
      imports = [
        (lib.modules.importApply ../../mesh/checks/fixture.nix {
          inherit top;
          gamma = true;
        })
      ];
      name = "mimir-replicas";

      nodes = lib.mkMerge [
        (lib.genAttrs ["alpha" "beta" "gamma"] (_: {
          imports = [top.self.modules.nixos.telemetry];
          system.services.mimir = {config, ...}: {
            imports = [
              top.self.modules.service.mimir
              cache.memcached.clients.mimir.module
            ];
            systemd.service.wantedBy = lib.mkOverride 900 [];
            idr.mesh = {
              id = mimirId;
              peers.${cache.mesh.id}.dependency = true;
              peers.${s3Id} = {inherit psk;};
              peers.${appId} = {
                inherit psk;
                inbound.http = {
                  proto = "tcp";
                  port = 8080;
                };
              };
            };
            idr.secrets.s3-key.template = "public-test-secret";
            idr.mimir = {
              replicas = {
                enable = true;
                inherit psk;
              };
              settings.frontend = {
                cache_results = true;
                results_cache = {
                  backend = "memcached";
                  memcached.addresses = "dns+${config.idr.memcached-client.mimir.address}";
                };
              };
              settings.blocks_storage = {
                backend = "s3";
                s3 = {
                  endpoint = "${s3Id}.mesh:7070";
                  bucket_name = bucket;
                  access_key_id = "public-test-access";
                  secret_access_key = config.idr.secrets.s3-key;
                  insecure = true;
                };
              };
              rules.anonymous.replicas.recording = {
                interval = "2s";
                query_offset = "1s";
                rules = [
                  {
                    record = "mimir:replicas:recorded";
                    expr = "replica_probe";
                  }
                ];
              };
            };
          };
          specialisation.roll.configuration.system.services.mimir.idr.mimir.settings.limits.max_global_series_per_user = 100000;
        }))
        {
          alpha = {
            system.services.app.idr.mesh.peers.${mimirId} = {inherit psk;};
            system.services.cache = {
              imports = [top.self.modules.service.memcached];
              idr.mesh.id = "ca0000000001";
              idr.memcached = {
                memoryMiB = 32;
                metrics.enable = true;
                clients.mimir = {
                  meshId = mimirId;
                  psk.exec = "printf %s ${lib.escapeShellArg meshFixture.psk}";
                };
              };
            };
            system.services.s3 = lib.modules.importApply ../../testing/s3.nix {
              inherit top psk;
              meshId = s3Id;
              buckets = [bucket];
              clients = [mimirId];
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

          local = "http://[::1]:8080"
          cluster = "http://${mimirId}.mesh:8080"
          curl = "curl --globoff --noproxy '*' --fail --silent --show-error --connect-timeout 2 --max-time 5 "
          tenant = "X-Scope-OrgID: anonymous"

          def push(service, address, metric, value, timestamp_ns=None):
              point = {"timeUnixNano": str(timestamp_ns or time.time_ns()), "asDouble": value}
              gauge = {"name": metric, "gauge": {"dataPoints": [point]}}
              payload = {"resourceMetrics": [{"scopeMetrics": [{"metrics": [gauge]}]}]}
              return inside(
                  curl + f"-H '{tenant}' -H 'Content-Type: application/json' "
                  f"--data-binary {shlex.quote(json.dumps(payload))} '{address}/otlp/v1/metrics'",
                  service,
              )

          def query(service, address, metric, value):
              return inside(
                  curl + f"-H '{tenant}' '{address}/prometheus/api/v1/query' -G --data-urlencode 'query={metric}'",
                  service,
              ) + f" | jq -e '.data.result | length == 1 and .[0].value[1] == \"{value}\"'"

          def ring_members(component, size):
              return inside(curl + f"'{local}/metrics'", "mimir") + f" | grep -Fx 'cortex_ring_members{{name=\"{component}\",state=\"ACTIVE\"}} {size}'"

          def mesh_address(machine):
              address = inside("ip -j -6 address show dev idr-mesh scope global", "mimir")
              info = json.loads(machine.succeed(address))[0]["addr_info"]
              address, = [entry["local"] for entry in info if entry.get("prefixlen") == 128]
              return address

          def ready_addresses():
              _, records = alpha.execute(inside("getent ahostsv6 ${mimirId}.mesh"))
              return {line.split()[0] for line in records.splitlines() if line}

          def invocation(machine):
              return machine.succeed("systemctl show --property=InvocationID --value mimir.service").strip()

          def wait_for_replicas():
              for machine in members.values():
                  machine.wait_until_succeeds("systemctl is-active mimir.service", timeout=timedelta(seconds=55))
                  machine.wait_until_succeeds(ring_members("ingester", 3), timeout=timedelta(seconds=20))

          setup_mesh()
          alpha.wait_for_unit("s3.service", timeout=timedelta(seconds=40))
          wait_registered(alpha, "s3")
          wait_registered(alpha, "cache")
          alpha.wait_for_unit("cache-exporter.service")
          scores = alpha.succeed("systemd-analyze security --no-pager --threshold=15 cache.service cache-exporter.service")
          print([line for line in scores.splitlines() if "exposure level" in line])

          with subtest("cold-start three replicas into one ring"):
              for machine in members.values():
                  machine.succeed("systemctl start --no-block mimir.service")
              wait_for_replicas()
              for name in ("store-gateway", "compactor", "ruler"):
                  beta.wait_until_succeeds(ring_members(name, 3), timeout=timedelta(seconds=15))
              addresses = {name: mesh_address(machine) for name, machine in members.items()}
              all_addresses = set(addresses.values())
              assert len(all_addresses) == 3
              retry(lambda _: ready_addresses() == all_addresses, timeout=timedelta(seconds=15))
              beta.fail(inside(curl + f"'http://[{addresses['alpha']}]:8080/ready'", "mimir"))

          with subtest("replicas share cached range results and keep serving while the cache is down"):
              # Mimir skips the last ten minutes and ranges not aligned to the query step.
              start = (int(time.time()) // 60 - 15) * 60
              alpha.succeed(push("mimir", local, "cache_probe", 73, start * 10**9))
              history = inside(
                  curl + f"-H '{tenant}' '{local}/prometheus/api/v1/query_range?query=cache_probe&start={start}&end={start+60}&step=60'",
                  "mimir",
              ) + """ | jq -e '.data.result[0].values | map(.[1]) == ["73", "73"]'"""
              metrics = inside(curl + "http://127.0.0.1:9150/metrics", "cache")

              def cache_count(command):
                  return metrics + f""" | grep -F 'memcached_commands_total{{command="{command}",status="hit"}} '"""

              def used(machine, command):
                  machine.succeed(history)
                  return int(alpha.succeed(cache_count(command)).split()[-1]) > 0

              def warm_cache():
                  alpha.wait_until_succeeds(cache_count("get") + " | grep -q ' 0$'", timeout=15)
                  retry(lambda _: used(beta, "set"), timeout_seconds=45)
                  retry(lambda _: used(gamma, "get"), timeout_seconds=45)

              previous = invocation(beta)
              warm_cache()
              alpha.succeed("systemctl stop cache.service")
              beta.succeed(history)
              alpha.succeed("systemctl start cache.service")
              warm_cache()
              assert invocation(beta) == previous

          with subtest("read samples from another replica and evaluate a rule"):
              alpha.succeed(push("mimir", local, "replica_probe", 42))
              beta.wait_until_succeeds(query("mimir", local, "replica_probe", 42), timeout=timedelta(seconds=15))
              gamma.wait_until_succeeds(query("mimir", local, "mimir:replicas:recorded", 42), timeout=timedelta(seconds=65))

          with subtest("read and write with a replica stopped"):
              alpha.succeed("systemctl stop mimir.service", timeout=timedelta(seconds=65))
              beta.wait_until_succeeds(ring_members("ingester", 2), timeout=timedelta(seconds=15))
              retry(lambda _: ready_addresses() == {addresses["beta"], addresses["gamma"]}, timeout=timedelta(seconds=15))
              gamma.succeed(query("mimir", local, "replica_probe", 42))
              beta.succeed(push("mimir", local, "replica_during_stop", 6))
              gamma.wait_until_succeeds(query("mimir", local, "replica_during_stop", 6), timeout=timedelta(seconds=15))
              alpha.succeed("test -n \"$(find /var/lib/s3/buckets/${bucket}/anonymous -name meta.json -print -quit)\"")
              alpha.succeed("systemctl start --no-block mimir.service")
              wait_for_replicas()
              retry(lambda _: ready_addresses() == all_addresses, timeout=timedelta(seconds=15))

          with subtest("write and read through the mesh while all three configurations switch"):
              before = {name: invocation(machine) for name, machine in members.items()}
              switch = "/run/booted-system/specialisation/roll/bin/switch-to-configuration test"
              for machine in members.values():
                  machine.succeed(
                      "systemd-run --no-block --unit=mimir-check-switch --property=Type=oneshot "
                      f"--property=RemainAfterExit=yes --property=TimeoutStartSec=185s {switch}"
                  )

              deadline = time.monotonic() + 185
              withdrawn = set()
              samples = 0
              while True:
                  ready = ready_addresses()
                  assert ready <= all_addresses and len(ready) >= 2, ready
                  withdrawn.update(all_addresses - ready)
                  states = [
                      machine.succeed("systemctl show -p ActiveState --value mimir-check-switch.service").strip()
                      for machine in members.values()
                  ]
                  assert all(state in ("activating", "active") for state in states), states
                  samples += 1
                  alpha.succeed(push("app", cluster, "replica_during_roll", samples), query("app", cluster, "replica_probe", 42))
                  if states == ["active"] * 3:
                      break
                  assert time.monotonic() < deadline, states
                  time.sleep(1)

              assert withdrawn == all_addresses, withdrawn
              wait_for_replicas()
              retry(lambda _: ready_addresses() == all_addresses, timeout=timedelta(seconds=15))
              for name, machine in members.items():
                  assert invocation(machine) != before[name]
                  machine.succeed("jq -e '.limits.max_global_series_per_user == 100000' /run/mimir-mimir/config.json")
                  machine.wait_until_succeeds(query("mimir", local, "count_over_time(replica_during_roll[5m])", samples), timeout=timedelta(seconds=15))

          with subtest("start a replica while its peers are cut off"):
              previous = invocation(alpha)
              for machine in (beta, gamma):
                  machine.block()
              alpha.succeed("systemctl kill --signal=KILL mimir.service")
              alpha.wait_until_succeeds(
                  f"test $(systemctl show -P InvocationID mimir.service) != {previous} && systemctl is-active mimir.service",
                  timeout=timedelta(seconds=60),
              )
              for machine in (beta, gamma):
                  machine.unblock()
              alpha.wait_until_succeeds(ring_members("ingester", 3), timeout=timedelta(seconds=60))
              alpha.succeed(push("mimir", local, "replica_after_cut", 7))
              gamma.wait_until_succeeds(query("mimir", local, "replica_after_cut", 7), timeout=timedelta(seconds=15))
        '';
    });
  };
}
