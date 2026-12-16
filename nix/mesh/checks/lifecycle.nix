top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.mesh-lifecycle = pkgs.testers.runNixOSTest ({
      config,
      meshFixture,
      ...
    }: let
      service = args:
        lib.recursiveUpdate (meshFixture.mkService args) {
          systemd.service.wantedBy = ["multi-user.target"];
        };
      client = id: peers:
        service {
          inherit id peers;
          body = "alpha";
        };
      replica =
        lib.recursiveUpdate (service {
          id = "333333333333";
          peers = ["222222222222" "333333333333"];
          body = "replica";
        }) {
          idr.mesh.instanceName = "orders-1";
          idr.mesh.aliases = "places";
        };
      backend = clientId:
        service {
          id = "333333333333";
          peers = [clientId "333333333333"];
          body = "beta";
        };
      renamed = lib.mapAttrs (_: machine: machine.specialisation.rename-client.configuration) config.nodes;
      droppedClient = config.nodes.beta.specialisation.drops-client.configuration;
      keeper = clientId:
        service {
          id = "444444444444";
          peers = [clientId];
          body = "keeper";
        };
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "mesh-lifecycle";
      globalTimeout = 15 * 60;
      defaults = {
        virtualisation = {
          memorySize = lib.mkForce 2048;
          writableStore = true;
        };
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
      };
      nodes.alpha = {
        imports = [./alert-tests.nix];
        system.services = {
          app = {
            idr.mesh.srv."333333333333"."_orders._tcp.seed" = 8080;
            idr.mesh.peers."444444444444".psk = meshFixture.secret "psk";
            idr.mesh.peers."333333333333".names = ["replicas.example.test" "*.replicas.example.test"];
            systemd.service.wantedBy = ["multi-user.target"];
          };
          replica = lib.recursiveUpdate replica {
            idr.mesh.weight = 7000;
            idr.mesh.dnsFallback = {
              value = "places";
              field = "voters";
            };
          };
        };
        specialisation = {
          # alpha as the RBAC host, deployed for a change that removes beta's
          # client peer before beta is.
          beta-drops-client.configuration = {config, ...}: {
            idr.etcd.clusters.main.rbac = let
              derived = meshFixture.rbac {
                alpha = config;
                beta = droppedClient;
              };
            in {
              roles = lib.mkForce derived.roles;
              users = lib.mkForce derived.users;
            };
          };
          # The mesh's units that workloads require change, as an update of
          # nixpkgs changes their store paths. The namespace's unit holds none.
          updated-units.configuration.systemd.services = {
            idr-network-dns-zones.restartTriggers = [(pkgs.writeText "dns-revision" "updated")];
          };
          updated-units.configuration.system.services.replica.idr.mesh.weight = lib.mkForce 70;
          # These follow updated-units with the same weight and shared values, so
          # the agent has nothing to send.
          fallback.configuration.system.services.replica.idr.mesh = {
            weight = lib.mkForce 70;
            dnsFallback.field = lib.mkForce "masters";
          };
          no-labels.configuration.system.services.replica.idr.mesh = {
            weight = lib.mkForce 70;
            aliases = lib.mkForce null;
            dnsFallback = lib.mkForce null;
            shared = lib.mkForce ["places" "places"];
          };
          revoke.configuration.system.services.app = lib.mkForce (client "222222222222" ["333333333333"]);
          disable-replica.configuration = {
            system.services.replica.systemd.service.enable = false;
            # Changes netd in the same switch, as a package update does.
            systemd.services.idr-mesh-netd.environment.IDR_MESH_TEST_GENERATION = "disable-replica";
          };
          # alpha is also the RBAC host, so the rename deploys the roles derived
          # from both machines' renamed configurations.
          rename-client.configuration = {
            system.services.app = lib.mkForce (client "555555555555" ["333333333333" "444444444444"]);
            system.services.replica.systemd.service.enable = false;
            idr.etcd.clusters.main.rbac = let
              derived = meshFixture.rbac renamed;
            in {
              roles = lib.mkForce derived.roles;
              users = lib.mkForce derived.users;
            };
          };
        };
      };
      nodes.beta = {
        system.services = {
          app = {
            idr.mesh.peers."333333333333".psk = meshFixture.secret "psk";
            idr.mesh.aliases = "places";
            idr.mesh.weight = 700;
            idr.network.restartOnAddressChange = true;
            systemd.service.wantedBy = ["multi-user.target"];
          };
          keeper = keeper "222222222222";
        };
        specialisation = {
          rename-client.configuration.system.services = {
            app = lib.mkForce (backend "555555555555");
            keeper = lib.mkForce (keeper "555555555555");
          };
          no-mesh.configuration = {
            system.services = lib.mkForce {};
            idr.mesh.enable = lib.mkForce false;
          };
          replica-name.configuration.system.services.app.idr.mesh.instanceName = replica.idr.mesh.instanceName;
          # Never deployed; it only describes beta after that change.
          drops-client.configuration.system.services = {
            app.idr.mesh.peers = lib.mkForce {"333333333333".psk = meshFixture.secret "psk";};
            keeper.idr.mesh.peers = lib.mkForce {};
          };
        };
      };

      testScript =
        meshFixture.script
        + ''
          import base64
          import ipaddress

          def live_records():
              records = []
              for item in registrations().get("kvs", []):
                  key = base64.b64decode(item["key"]).decode()
                  if "/instances/" not in key:
                      continue
                  service_id, instance_id = key.removeprefix(scope).split("/instances/")
                  suffix = service_id + instance_id
                  records.append({
                      **json.loads(base64.b64decode(item["value"])),
                      "service_id": service_id,
                      "instance_id": instance_id,
                      "lease": item["lease"],
                      "address": str(ipaddress.IPv6Address(
                          mesh_prefix + ":" + ":".join(suffix[index:index + 4] for index in range(0, 20, 4))
                      )),
                  })
              return records

          def registration(machine, service="app"):
              key = machine.succeed(f"cat /run/idr-mesh-keys/{service}/public-key").strip()
              matches = [record for record in live_records() if record["publicKey"] == key]
              assert len(matches) == 1, matches
              record = matches[0]
              del record["lease"]
              return record

          def wait_records(count, absent=frozenset(), timeout=60):
              def ready(_):
                  records = live_records()
                  return len(records) == count and absent.isdisjoint(r["publicKey"] for r in records)
              retry(ready, timeout_seconds=timeout)

          def dns_answers(machine, service_id, service="app"):
              status, output = machine.execute(inside(f"getent ahostsv6 {service_id}.mesh", service))
              # Failure to enter the workload is never an empty DNS answer.
              if status not in (0, 2):
                  return None
              return {str(ipaddress.IPv6Address(line.split()[0])) for line in output.splitlines()}

          def expect_dns(machine, service_id, addresses, service="app"):
              retry(lambda _: dns_answers(machine, service_id, service) == set(addresses), timeout_seconds=60)

          def expect_weighted(name, preferred, other):
              # Ask CoreDNS directly, bypassing libc's caching and address ordering.
              query = inside("${lib.getExe' pkgs.pkgsLinux.dig "dig"} +short +tries=1 +time=1 -f -")
              batch = f"seq 96 | sed 's/.*/{name}. AAAA/' | {query}"
              def weighted(_):
                  ips = [str(ipaddress.IPv6Address(ip)) for ip in alpha.succeed(batch).splitlines() if ":" in ip]
                  return (len(ips) == 192
                          and all(set(ips[i:i+2]) == {preferred, other} for i in range(0, 192, 2))
                          and ips[::2].count(preferred) >= 72)
              retry(weighted, timeout_seconds=30)

          def expect_response(machine, target, body, service="app"):
              machine.wait_until_succeeds(request(target, service) + f" | grep -Fx '{body}'", timeout=90)

          def peer_keys(machine, service="app"):
              return set(machine.succeed(f"ip netns exec idr-mesh-{service} wg show idr-mesh peers").split())

          def invocation(machine, unit):
              return machine.succeed(f"systemctl show {unit}.service --property=InvocationID --value").strip()

          def expect_clean_state(machine, services):
              def clean(_):
                  for service in services:
                      status = json.loads(machine.succeed(f"jq -c .state /run/idr-mesh-apply/{service}/psk.json 2>/dev/null || echo '[]'"))
                      if any(entry["installed"] != entry["agreed"] for entry in status):
                          return False
                      if {entry["publicKey"] for entry in status} != peer_keys(machine, service):
                          return False
                  return True
              retry(clean, timeout_seconds=60)

          def deploy(machine, generation):
              machine.succeed(f"/run/booted-system/specialisation/{generation}/bin/switch-to-configuration test", timeout=180)

          setup_mesh()
          for machine, name in [(alpha, "replica"), (beta, "keeper")]:
              machine.wait_for_unit(f"{name}.service")
              wait_registered(machine, name)
          wait_records(4)

          with subtest("allocate independent replicas and the first free UDP ports during concurrent startup"):
              records = live_records()
              replicas = [record for record in records if record["service_id"] == "333333333333"]
              assert len(replicas) == 2
              assert len({record["instance_id"] for record in replicas}) == 2
              assert len({record["publicKey"] for record in records}) == 4
              for host in ["192.168.1.1", "192.168.1.2"]:
                  assert {record["port"] for record in records if host in record["publicAddresses"]} == {30001, 30002}
              expect_dns(alpha, "333333333333", [record["address"] for record in replicas])
              local_replica = registration(alpha, "replica")
              remote_replica = registration(beta)
              assert local_replica["instanceName"] == "orders-1"
              for name in ["333333333333.mesh", "replicas.example.test", "www.replicas.example.test"]:
                  expect_weighted(name, local_replica["address"], remote_replica["address"])
              expect_response(alpha, local_replica["address"], "replica")
              expect_response(alpha, remote_replica["address"], "beta")
              expect_dns(alpha, "333333333333", [remote_replica["address"]], "replica")
              expect_dns(beta, "333333333333", [local_replica["address"]])
              expect_response(alpha, "beta", "beta", "replica")
              expect_response(beta, "333333333333", "replica")
              expect_dns(alpha, "444444444444", [], "replica")
              expect_response(alpha, "444444444444", "keeper")
              expect_clean_state(alpha, ["app", "replica"])
              expect_clean_state(beta, ["app", "keeper"])

          with subtest("report each workload's mesh state to operators and the telemetry collector"):
              def settled(_):
                  state = json.loads(alpha.succeed("idr-mesh status"))
                  workloads = state["workloads"]
                  return set(workloads) == {"app", "replica"} and bool(state["publicAddresses"]) and all(
                      w["up"]
                      and w["instance"] == registration(alpha, name)["instance_id"]
                      and w["discoveredRevision"] == w["appliedRevision"]
                      and w["pskMismatches"] == 0
                      and w["wireguard"]["peers"] > 0
                      and w["wireguard"]["recentHandshakes"] == w["wireguard"]["peers"]
                      for name, w in workloads.items()
                  )
              retry(settled, timeout_seconds=60)
              metrics = "/run/idr-mesh-metrics/mesh.prom"
              # The metrics unit can ask systemd for the reload result.
              alpha.wait_until_succeeds(
                  f"grep -Fx 'idr_mesh_reload_failed{{workload=\"app\",service=\"222222222222\"}} 0' {metrics}",
                  timeout=60,
              )
              alpha.wait_until_succeeds(
                  f"grep -Fx 'idr_mesh_workload_registered{{workload=\"app\",service=\"222222222222\"}} 1' {metrics}",
                  timeout=60,
              )
              alpha.succeed(f"grep -Fx 'idr_mesh_psk_mismatches{{workload=\"replica\",service=\"333333333333\"}} 0' {metrics}")
              # Root copies them for the collector.
              alpha.wait_until_succeeds(
                  "grep -Fx 'idr_mesh_psk_mismatches{workload=\"replica\",service=\"333333333333\"} 0' /run/idr-telemetry/files/idr-mesh/mesh.prom",
                  timeout=30,
              )

          with subtest("read only what changed from etcd, and a whole service only after a deletion"):
              def asked():
                  sample = alpha.succeed("idr-mesh metrics /run/mesh-test.prom && cat /run/mesh-test.prom").splitlines()
                  counters = [line.split(" ") for line in sample if line.startswith(("idr_mesh_discovery_", "idr_mesh_etcd_"))]
                  return {name: float(value) for name, value in counters}

              def reads(kind):
                  return f'idr_mesh_discovery_reads_total{{mesh="{mesh_prefix}",kind="{kind}"}}'

              # Both of alpha's workloads watch the service, each with reads of its own.
              def wait_both(kind, before):
                  retry(lambda _: asked()[reads(kind)] >= before[reads(kind)] + 2, timeout_seconds=60)
                  return asked()

              unrelated = scope + "333333333333/unrelated"
              before = asked()
              assert before[reads("full")] > 0, before
              for kind in ("new", "reused"):
                  assert before[f'idr_mesh_etcd_logins_total{{mesh="{mesh_prefix}",kind="{kind}"}}'] > 0, before
              # The counters come with a delay. A sample that counts the first
              # change counts every full read before it too.
              alpha.succeed(admin + f"put {unrelated} first")
              before = wait_both("incremental", before)
              alpha.succeed(admin + f"put {unrelated} second")
              after = wait_both("incremental", before)
              assert after[reads("full")] == before[reads("full")], (before, after)
              alpha.succeed(admin + f"del {unrelated}")
              before = wait_both("full", after)

              # A deletion and an insertion can leave the total unchanged.
              # Losing beta's health report must still withdraw it from DNS.
              health = scope + "333333333333/health/" + remote_replica["instance_id"]
              saved_health = json.loads(alpha.succeed(admin + f"get {health} -w json"))["kvs"][0]
              swap = f"printf '\\ndel {health}\\nput {unrelated} third\\n\\n\\n' | " + admin + "txn"
              assert "SUCCESS" in alpha.succeed(swap)
              wait_both("full", before)
              expect_dns(alpha, "333333333333", [local_replica["address"]])
              report = base64.b64decode(saved_health["value"]).decode()
              alpha.succeed(admin + f"put --lease={int(saved_health['lease']):x} {health} '{report}'",
                            admin + f"del {unrelated}")
              expect_dns(alpha, "333333333333", [local_replica["address"], remote_replica["address"]])

          with subtest("restart registration without changing the live namespace or instance"):
              before = registration(beta)
              app_invocation = invocation(beta, "app")
              namespace_invocation = invocation(beta, "idr-mesh-netns@app")
              beta.succeed("systemctl restart idr-mesh-agent.service")
              wait_registered(beta)
              assert registration(beta) == before
              assert invocation(beta, "app") == app_invocation
              assert invocation(beta, "idr-mesh-netns@app") == namespace_invocation
              assert alpha.succeed(request(before["address"])).strip() == "beta"
              beta.succeed("systemctl restart app.service")
              beta.wait_for_unit("app.service")
              wait_registered(beta)
              assert registration(beta) == before
              assert invocation(beta, "idr-mesh-netns@app") == namespace_invocation
              expect_response(alpha, before["address"], "beta")

          with subtest("replace the address of a running workload in the same namespace"):
              previous = invocation(beta, "app")
              beta.succeed("systemctl stop idr-mesh-agent", "rm /var/lib/idr-mesh-agent/app/instance-id", "systemctl start idr-mesh-agent")
              wait_registered(beta)
              retry(lambda _: invocation(beta, "app") not in ("", previous), timeout_seconds=60)
              assert invocation(beta, "idr-mesh-netns@app") == namespace_invocation
              wait_records(4)
              moved = registration(beta)["address"]
              assert moved != before["address"]
              expect_response(alpha, moved, "beta")

          with subtest("rewrite state of another release without retiring or recreating the workload"):
              before = registration(beta)
              namespace = invocation(beta, "idr-mesh-netns@app")
              versioned = "/run/idr-mesh-netd/*.json /run/idr-mesh-apply/*/*.json /run/idr-mesh-agent/peers/*.json"
              versions = f"jq -c '[input_filename, .version]' {versioned}"
              # As after switching to a release with other state formats, for example a rollback.
              beta.succeed(
                  "systemctl stop idr-mesh-agent.service idr-mesh-netd.service",
                  f"{versions} > /tmp/versions",
                  f"for f in {versioned}; do jq '.version += 1' \"$f\" > /tmp/state && cat /tmp/state > \"$f\"; done",
                  "systemctl start idr-mesh-agent.service idr-mesh-netd.service",
              )
              beta.wait_until_succeeds(f"{versions} | cmp - /tmp/versions", timeout=60)
              wait_registered(beta)
              assert registration(beta) == before
              assert invocation(beta, "idr-mesh-netns@app") == namespace
              beta.succeed("! ls /var/lib/idr-mesh-agent/app/registrations | grep -q retiring")
              expect_response(alpha, before["address"], "beta")

          with subtest("replace rebooted instances and withdraw their previous identities"):
              previous_keys = {registration(beta, name)["publicKey"] for name in ["app", "keeper"]}
              alpha_invocation = invocation(alpha, "app")
              # As after netd exits while idle.
              beta.succeed("systemctl stop idr-mesh-netd.service")
              # What the mesh wrote for workloads goes at a boot; the keys of
              # services' CAs stay.
              beta.succeed("touch /var/lib/idr-mesh/drafts/left-over /var/lib/idr-mesh-ca/kept")
              beta.reboot()
              beta.wait_for_shutdown()
              beta.start()
              for name in ["app", "keeper"]:
                  beta.wait_for_unit(f"{name}.service")
                  wait_registered(beta, name)
              wait_records(4, previous_keys, timeout=90)
              beta.succeed("test ! -e /var/lib/idr-mesh/drafts/left-over", "test -e /var/lib/idr-mesh-ca/kept", "test -d /var/lib/idr-mesh/shared")
              assert "Failed with result" not in beta.succeed("journalctl -b -1 -o cat -u 'idr-mesh-netns@*'")
              current_beta = registration(beta)
              expect_dns(alpha, "333333333333", [registration(alpha, "replica")["address"], current_beta["address"]])
              expect_dns(alpha, "444444444444", [registration(beta, "keeper")["address"]])
              expect_response(alpha, current_beta["address"], "beta")
              expect_response(alpha, "444444444444", "keeper")
              retry(lambda _: previous_keys.isdisjoint(peer_keys(alpha)), timeout_seconds=60)
              assert invocation(alpha, "app") == alpha_invocation
              expect_clean_state(alpha, ["app", "replica"])
              expect_clean_state(beta, ["app", "keeper"])

          with subtest("a changed unit that workloads require reloads, and the workloads keep running"):
              units = ["app", "replica", "idr-mesh-netns@app", "idr-mesh-netns@replica", "idr-network-dns", "idr-networkd"]
              invocations = {unit: invocation(alpha, unit) for unit in units}
              deploy(alpha, "updated-units")
              for unit in units:
                  assert invocation(alpha, unit) == invocations[unit], unit
              # The same two addresses now have the opposite 10:1 preference.
              expect_weighted("333333333333.mesh", current_beta["address"], local_replica["address"])
              # Either instance of the service answers.
              assert alpha.succeed(request("beta")).strip() in ["beta", "replica"]
              alpha.succeed("journalctl -u idr-network-dns.service --grep Reload")

          with subtest("withdraw a stopped application from service DNS without losing its identity"):
              stopped = registration(beta)
              replica = registration(alpha, "replica")["address"]
              beta.succeed("systemctl stop app.service")
              def down(_):
                  app = json.loads(beta.succeed("idr-mesh status"))["workloads"]["app"]
                  return app["up"] and not app["ready"] and not app["active"]
              retry(down, timeout_seconds=30)
              # The tunnel remains available to other units in the namespace.
              expect_dns(alpha, "333333333333", [replica])
              assert stopped["publicKey"] in peer_keys(alpha)
              beta.succeed("systemctl start app.service")
              wait_registered(beta)
              started = registration(beta)
              assert started["address"] == stopped["address"]
              assert started["publicKey"] == stopped["publicKey"]
              expect_dns(alpha, "333333333333", [replica, started["address"]])
              expect_response(alpha, started["address"], "beta")

          with subtest("move a name to another address without moving the instance ID"):
              def resolves(address, name="orders-1", machine=alpha):
                  text = machine.execute(inside("cat /run/idr-mesh/peers/333333333333.hosts"))[1]
                  return [str(ipaddress.IPv6Address(line.split()[0])) for line in text.splitlines() if line.endswith(f" {name}")] == [address]

              # The labels of the service's instances, proposed where one runs.
              def label(machine, unit, aliases, **lists):
                  home = f"/var/lib/idr-mesh/shared/{unit}/{mesh_prefix.replace(':', '-')}-333333333333"
                  revision = machine.succeed(f"jq .revision {home}/values/333333333333/places.json 2>/dev/null || echo null")
                  proposal = json.dumps({"replaces": json.loads(revision), "value": {"aliases": aliases, **lists}})
                  machine.succeed(
                      f"printf %s '{proposal}' | install -m 0640 -g idr-mesh /dev/stdin /var/lib/idr-mesh/drafts/places.json",
                      f"mv -T /var/lib/idr-mesh/drafts/places.json {home}/proposals/places.json",
                  )

              retry(lambda _: resolves(replica), timeout_seconds=30)
              expect_dns(alpha, "orders-1.333333333333", [replica])
              expect_dns(alpha, "orders-1.333333333333", [replica], "replica")
              label(alpha, "replica", {"seat-1": "orders-1"}, voters=["orders-2"], masters=["orders-3"])
              expect_dns(beta, "seat-1.333333333333", [replica])
              expect_dns(alpha, "seat-1.333333333333", [replica], "replica")
              retry(lambda _: resolves(replica, "seat-1", beta), timeout_seconds=30)
              expect_dns(alpha, "orders-2.333333333333", ["ff00::"], "replica")
              # Another service reads the names, not the labels.
              for name in ["seat-1", "orders-2"]:
                  expect_dns(alpha, f"{name}.333333333333", [])
              # Nothing but the configuration tells of this change.
              deploy(alpha, "fallback")
              expect_dns(alpha, "orders-3.333333333333", ["ff00::"], "replica")
              expect_dns(alpha, "orders-2.333333333333", [], "replica")
              # As after netd exits while idle.
              alpha.succeed("systemctl stop idr-mesh-netd.service")
              deploy(alpha, "no-labels")
              expect_dns(alpha, "orders-3.333333333333", [], "replica")
              expect_dns(alpha, "seat-1.333333333333", [], "replica")
              srv = inside("${lib.getExe' pkgs.pkgsLinux.dig "dig"} +short SRV _orders._tcp.seed.333333333333.mesh")
              alpha.wait_until_succeeds(srv + " | grep -Fx '0 0 8080 orders-1.333333333333.mesh.'")
              saved = registration(beta)
              deploy(beta, "replica-name")
              wait_records(3, {saved["publicKey"]})
              beta.wait_until_succeeds("journalctl -u idr-mesh-agent.service --grep 'instance name is in use'", timeout=30)
              assert resolves(replica)
              alpha.succeed("systemctl stop idr-mesh-netns@replica.service")
              retry(lambda _: resolves(saved["address"]), timeout_seconds=60)
              assert registration(beta)["instanceName"] == "orders-1"
              expect_dns(alpha, "orders-1.333333333333", [saved["address"]])
              expect_response(alpha, saved["address"], "beta")
              # The label follows the name, and a new label needs no restart.
              expect_dns(beta, "seat-1.333333333333", [saved["address"]])
              labelled = invocation(beta, "app")
              label(beta, "app", {"seat-2": "orders-1"})
              expect_dns(beta, "seat-2.333333333333", [saved["address"]])
              expect_dns(beta, "seat-1.333333333333", [])
              retry(lambda _: resolves("::1", "seat-2", beta), timeout_seconds=30)
              # An idle netd exits with the zone and hosts file in place.
              beta.succeed("systemctl stop idr-mesh-netd.service")
              label(beta, "app", {})
              expect_dns(beta, "seat-2.333333333333", [])
              expect_dns(beta, "orders-1.333333333333", [saved["address"]])
              assert resolves("::1", machine=beta) and not resolves("::1", "seat-2", beta)
              assert invocation(beta, "app") == labelled
              beta.succeed("/run/booted-system/bin/switch-to-configuration test", timeout=180)
              alpha.succeed("systemctl start replica.service")
              retry(lambda _: resolves(replica), timeout_seconds=60)

          with subtest("keep the peers of a service the agent may no longer read until access returns"):
              beta_etcd = etcd + "--user=mesh-beta:public-test-mesh-beta "
              present = (
                  "jq '.state.peers[] | select(.serviceId == \"222222222222\") | .registrationPresent' "
                  + "/run/idr-mesh-agent/peers/app.json | grep -Fx "
              )
              beta.wait_until_succeeds(present + "true")
              deploy(alpha, "beta-drops-client")
              beta.wait_until_fails(beta_etcd + f"get {scope}222222222222/ --prefix")
              # As after a reboot or a rollback, beta's agent starts again.
              beta.succeed("systemctl restart idr-mesh-agent.service")
              beta.wait_until_succeeds(
                  "journalctl -u idr-mesh-agent.service --grep 'No etcd access to mesh services 222222222222'"
              )
              beta.wait_until_succeeds(present + "false")
              assert beta.succeed(request("alpha")).strip() == "alpha"
              beta.succeed("idr-mesh status | jq -e '.workloads.app.deniedServices == [\"222222222222\"]'")
              metrics = beta.succeed("idr-mesh metrics /run/mesh-test.prom && cat /run/mesh-test.prom")
              assert 'idr_mesh_denied_services{workload="app",service="333333333333"} 1' in metrics, metrics
              alpha.succeed("/run/booted-system/bin/switch-to-configuration test", timeout=180)
              beta.wait_until_succeeds(present + "true", timeout=60)
              beta.succeed("idr-mesh status | jq -e '.workloads.app.deniedServices == []'")
              assert beta.succeed(request("alpha")).strip() == "alpha"

          with subtest("apply one-sided revocation on both peers without restarting unrelated traffic"):
              keeper_record = registration(beta, "keeper")
              invocations = {(machine.name, unit): invocation(machine, unit) for machine in [alpha, beta] for unit in ["app"]}
              replica_invocation = invocation(alpha, "replica")
              def app_lease():
                  return next(r["lease"] for r in live_records() if r["service_id"] == "222222222222")
              previous_lease = app_lease()
              deploy(alpha, "revoke")
              expect_dns(alpha, "444444444444", [])
              expect_dns(beta, "222222222222", [], "keeper")
              retry(lambda _: keeper_record["publicKey"] not in peer_keys(alpha) and not peer_keys(beta, "keeper"), timeout_seconds=60)
              alpha.fail(request(keeper_record["address"]))
              assert alpha.succeed(request("beta", "replica")).strip() == "beta"
              assert beta.succeed(request("alpha")).strip() == "alpha"
              for machine in [alpha, beta]:
                  for unit in ["app"]:
                      assert invocation(machine, unit) == invocations[(machine.name, unit)]
              assert invocation(alpha, "replica") == replica_invocation
              assert app_lease() == previous_lease
              expect_clean_state(alpha, ["app", "replica"])
              expect_clean_state(beta, ["app", "keeper"])

          with subtest("retire a disabled replica while keeping the remaining backend and application active"):
              removed = registration(alpha, "replica")
              alpha.succeed("systemctl stop idr-mesh-netd.service")
              deploy(alpha, "disable-replica")
              alpha.succeed(
                  "test -f /etc/idr-mesh/settings/replica.json",
                  "systemctl show replica.service --property=LoadState --value | grep -Fx masked",
              )
              wait_records(3, {removed["publicKey"]})
              alpha.wait_until_fails("systemctl is-active replica.service")
              alpha.wait_until_succeeds("test ! -e /run/netns/idr-mesh-replica")
              expect_dns(alpha, "333333333333", [registration(beta)["address"]])
              expect_dns(beta, "333333333333", [])
              retry(lambda _: removed["publicKey"] not in peer_keys(alpha) | peer_keys(beta), timeout_seconds=60)
              alpha.wait_until_succeeds("test ! -e /var/lib/idr-mesh-psk/replica")
              expect_clean_state(alpha, ["app"])
              expect_clean_state(beta, ["app", "keeper"])
              assert alpha.succeed(request("beta")).strip() == "beta"
              expect_response(alpha, "444444444444", "keeper")
              for machine in [alpha, beta]:
                  for unit in ["app"]:
                      assert invocation(machine, unit) == invocations[(machine.name, unit)]

          with subtest("a service ID change replaces its transport in the same namespace"):
              old_record = registration(alpha)
              namespace = "stat -Lc %i /run/netns/idr-mesh-app"
              original = alpha.succeed(namespace)
              old_transport = invocation(alpha, "idr-mesh-netns@app")
              beta_keeper = invocation(beta, "keeper")
              deploy(beta, "rename-client")
              deploy(alpha, "rename-client")
              alpha.wait_for_unit("app.service")
              # The declaration can reach the agent before netd has
              # assigned the port of the new transport.
              def renamed(_):
                  records = live_records()
                  return all(r["service_id"] != "222222222222" for r in records) and any(
                      r["service_id"] == "555555555555" and r["port"] == 30001 for r in records
                  )
              retry(renamed, timeout_seconds=60)
              changed = registration(alpha)
              assert changed["service_id"] == "555555555555"
              assert changed["address"] != old_record["address"]
              assert changed["port"] == 30001
              assert invocation(alpha, "idr-mesh-netns@app") != old_transport
              assert alpha.succeed(namespace) == original
              assert invocation(alpha, "app") != invocations[("alpha", "app")]
              assert invocation(beta, "app") == invocations[("beta", "app")]
              assert invocation(beta, "keeper") == beta_keeper
              expect_dns(beta, "222222222222", [])
              expect_dns(beta, "555555555555", [changed["address"]])
              expect_response(alpha, "beta", "beta")
              expect_response(alpha, "444444444444", "keeper")
              expect_response(beta, "555555555555", "alpha")
              expect_clean_state(alpha, ["app"])
              expect_clean_state(beta, ["app", "keeper"])
              # The roles change with the same deployment, so the old identity is
              # retired with or without a marker; either way nothing stays pending.
              alpha.wait_until_succeeds("! ls /var/lib/idr-mesh-agent/app/registrations | grep -q retiring")

          with subtest("follow the mesh to another etcd cluster"):
              # beta's agent misses the move, so alpha keeps beta's instances from the
              # old cluster as absent until beta registers them again.
              beta.succeed("systemctl stop idr-mesh-agent.service")
              assert json.loads(beta.succeed("idr-mesh status"))["workloads"]["app"]["instance"] is None
              # alpha's member starts over as a new cluster, as after replacing it.
              dropin = "/run/systemd/system/idr-etcd-main@alpha.service.d"
              alpha.succeed(
                  "systemctl stop idr-etcd-main@alpha.service",
                  "rm -rf /var/lib/private/idr-etcd-main@alpha/member",
                  f"mkdir -p {dropin}",
                  f"printf '[Service]\\nEnvironment=ETCD_INITIAL_CLUSTER_TOKEN=public-mesh-test-new\\n' > {dropin}/new.conf",
                  "systemctl daemon-reload",
                  "systemctl start idr-etcd-main@alpha.service",
                  "systemctl restart idr-etcd-rbac-main.service",
              )
              alpha.wait_until_succeeds(
                  "jq -e '.state.self.registrationPresent and (.state.peers | length == 2 and all(.registrationPresent | not))' "
                  "/run/idr-mesh-agent/peers/app.json",
                  timeout=90,
              )
              # The workload reads that the mesh no longer holds them.
              gone = inside("sh -c 'cat /run/idr-mesh/peers/*.json'") + " | jq -es 'map(.members[]) | length == 2 and all(.registered == false)'"
              alpha.wait_until_succeeds(gone, timeout=30)
              # The peers carried over from the old cluster still load after a restart.
              alpha.succeed("systemctl restart idr-mesh-agent.service")
              wait_registered(alpha)
              agent = alpha.succeed("systemctl show idr-mesh-agent.service --property=InvocationID --value").strip()
              alpha.fail(f"journalctl _SYSTEMD_INVOCATION_ID={agent} -o cat | grep -F 'peers/app.json: ignored'")
              expect_response(alpha, "beta", "beta")
              beta.succeed("systemctl start idr-mesh-agent.service")
              wait_records(3, timeout=90)
              alpha.wait_until_fails(gone, timeout=30)
              # Claims in the old cluster are given up, not retried.
              for machine in [alpha, beta]:
                  machine.wait_until_succeeds("! ls /var/lib/idr-mesh-agent/*/registrations | grep -q retiring", timeout=60)
              assert registration(alpha)["address"] == changed["address"]
              expect_response(alpha, "beta", "beta")
              expect_response(alpha, "444444444444", "keeper")
              expect_response(beta, "555555555555", "alpha")

          with subtest("follow an etcd cluster restored to an older revision"):
              # The same cluster starts over, as after restoring an older backup.
              alpha.succeed(
                  "systemctl stop idr-etcd-main@alpha.service",
                  "rm -rf /var/lib/private/idr-etcd-main@alpha/member",
                  "systemctl start idr-etcd-main@alpha.service",
                  "systemctl restart idr-etcd-rbac-main.service",
              )
              def caught_up(_):
                  current = json.loads(alpha.succeed(admin + "endpoint status --write-out=json"))[0]["Status"]["header"]["revision"]
                  revisions = {
                      machine.name: json.loads(machine.succeed("cat /run/idr-mesh-agent/peers/app.json"))["state"]["revision"]
                      for machine in [alpha, beta]
                  }
                  print(f"etcd at revision {current}, snapshots at {revisions}")
                  return all(revision <= current for revision in revisions.values())
              try:
                  retry(caught_up, timeout_seconds=90)
              except Exception:
                  for machine in [alpha, beta]:
                      machine.execute("journalctl --unit=idr-mesh-agent.service --since=-3min --output=short-monotonic >&2; idr-mesh status >&2")
                  raise
              wait_records(3, timeout=90)
              expect_response(alpha, "beta", "beta")
              expect_response(beta, "555555555555", "alpha")

          with subtest("remove the mesh from a machine without failing the switch"):
              # As after netd exits while idle.
              beta.succeed("systemctl stop idr-mesh-netd.service")
              # What the mesh wrote for workloads goes at a boot; the keys of
              # services' CAs stay.
              deploy(beta, "no-mesh")
              beta.fail("systemctl list-units --failed --plain --no-legend | grep -F idr-mesh")
        '';
    });
  };
}
