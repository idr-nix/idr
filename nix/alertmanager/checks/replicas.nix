top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    alertmanagerId = "a1e100000001";
    recorderId = "a1e100000002";
    recorderPort = 9080;
    state = "/var/lib/alertmanager-recorder";
    netcat = lib.getExe' pkgs.pkgsLinux.netcat-openbsd "nc";
    recorder = pkgs.pkgsLinux.writeText "alertmanager-webhook.py" ''
      import json
      import socket
      from http.server import BaseHTTPRequestHandler, HTTPServer

      class Recorder(HTTPServer):
          address_family = socket.AF_INET6

      class Handler(BaseHTTPRequestHandler):
          def do_POST(self):
              payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
              entry = {"source": self.client_address[0], "alert": payload["groupLabels"]["alertname"]}
              with open("notifications.jsonl", "a") as log:
                  log.write(json.dumps(entry) + "\n")
              self.send_response(204)
              self.end_headers()

      Recorder(("::", ${toString recorderPort}), Handler).serve_forever()
    '';
  in {
    checks.alertmanager-replicas = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      psk = meshFixture.secret "psk";
    in {
      name = "alertmanager-replicas";
      imports = [
        (lib.modules.importApply ../../mesh/checks/fixture.nix {
          inherit top;
          gamma = true;
        })
      ];

      nodes = lib.mkMerge [
        (lib.genAttrs ["alpha" "beta" "gamma"] (_: {
          system.services.alertmanager = {
            imports = [top.self.modules.service.alertmanager];
            idr.mesh = {
              id = alertmanagerId;
              peers.${recorderId} = {
                inherit psk;
                inbound.http = {
                  proto = "tcp";
                  port = 9093;
                };
              };
            };
            idr.alertmanager = {
              replicas = {
                enable = true;
                inherit psk;
              };
              settings = {
                route = {
                  receiver = "recorder";
                  group_by = ["alertname"];
                  group_wait = "1s";
                  group_interval = "5s";
                };
                receivers = [
                  {
                    name = "recorder";
                    webhook_configs = [
                      {
                        url = "http://${recorderId}.mesh:${toString recorderPort}/";
                        send_resolved = false;
                      }
                    ];
                  }
                ];
              };
            };
          };
          specialisation.changed.configuration.system.services.alertmanager.process.flags."--log.level" = "debug";
        }))
        {
          alpha.system.services.recorder = {
            imports = [top.self.modules.service.mesh];
            idr.mesh = {
              id = recorderId;
              peers.${alertmanagerId} = {
                inherit psk;
                inbound.http = {
                  proto = "tcp";
                  port = recorderPort;
                };
              };
              healthChecks.ready.tcp.port = recorderPort;
            };
            process.argv = [(lib.getExe pkgs.pkgsLinux.python3) recorder];
            systemd.service.serviceConfig = {
              DynamicUser = true;
              StateDirectory = baseNameOf state;
              WorkingDirectory = state;
            };
          };
        }
      ];

      testScript =
        meshFixture.script
        + ''
          import shlex
          import time
          from datetime import datetime, timedelta, timezone

          def api_request(host, path, payload=None):
              command = "curl -gfsS --noproxy '*' --connect-timeout 2 --max-time 4"
              if payload is not None:
                  command += " --json " + shlex.quote(json.dumps(payload))
              return inside(f"{command} 'http://{host}:9093/api/v2/{path}'", "recorder")

          def alert(name):
              return [{"labels": {"alertname": name}}]

          def wait_cluster(hosts):
              expected = shlex.quote(json.dumps(sorted(f"{host}:9094" for host in hosts)))
              check = (f" | jq -e --argjson peers {expected} "
                       "'.cluster | .status == \"ready\" and (.peers | map(.address) | sort) == $peers'")
              for host in hosts:
                  alpha.wait_until_succeeds(api_request(host, "status") + check, timeout=timedelta(seconds=60))

          def published_addresses():
              status, output = alpha.execute(inside(f"getent ahostsv6 {cluster}", "recorder"), timeout=timedelta(seconds=5))
              return {line.split()[0] for line in output.splitlines()} if status == 0 else set()

          def wait_dns(expected):
              retry(lambda _: published_addresses() == expected, timeout=timedelta(seconds=30))

          def read_silence(host, silence_id):
              return api_request(host, f"silence/{silence_id}") + " | jq -e '.status.state == \"active\"'"

          def notifications():
              return [json.loads(line) for line in alpha.succeed("cat ${state}/notifications.jsonl").splitlines()]

          def invocation(machine):
              return machine.succeed("systemctl show -p InvocationID --value alertmanager.service").strip()

          cluster = "${alertmanagerId}.mesh"
          address_command = "ip -j -6 address show dev idr-mesh scope global | jq -er '.[0].addr_info[] | select(.prefixlen == 128) | .local'"

          with subtest("a deployment starts the first replica without its peers"):
              alpha.start()
              alpha.wait_for_unit("recorder.service")
              alpha.wait_for_unit("alertmanager.service", timeout=timedelta(seconds=90))
              alpha.wait_for_unit("multi-user.target", timeout=timedelta(seconds=60))
              first = invocation(alpha)
              alpha.succeed("/run/booted-system/specialisation/changed/bin/switch-to-configuration test", timeout=timedelta(seconds=60))
              assert invocation(alpha) != first
              address = alpha.succeed(inside(address_command, "alertmanager")).strip()
              wait_dns({address})
              wait_cluster([f"[{address}]"])

          start_all()
          for machine in members.values():
              machine.wait_for_unit("alertmanager.service", timeout=timedelta(seconds=90))

          addresses = {name: machine.succeed(inside(address_command, "alertmanager")).strip() for name, machine in members.items()}
          hosts = {name: f"[{address}]" for name, address in addresses.items()}
          all_addresses = set(addresses.values())
          wait_dns(all_addresses)
          wait_cluster(hosts.values())

          with subtest("gossip and the HTTP API are open to their declared peers"):
              alpha.fail(inside(f"${netcat} -6 -z -w 2 {addresses['beta']} 9094", "recorder"))
              alpha.fail(inside(f"${netcat} -6 -z -w 2 {addresses['beta']} 9093", "alertmanager"))

          with subtest("silences propagate and the cluster deduplicates notifications"):
              now = datetime.now(timezone.utc)
              silence = {
                  "matchers": [{"name": "alertname", "value": "Silenced", "isRegex": False}],
                  "startsAt": (now - timedelta(minutes=1)).isoformat(),
                  "endsAt": (now + timedelta(hours=1)).isoformat(),
                  "createdBy": "test",
                  "comment": "Replicated silence",
              }
              silence_id = json.loads(alpha.succeed(api_request(hosts["alpha"], "silences", silence)))["silenceID"]
              for host in hosts.values():
                  alpha.wait_until_succeeds(read_silence(host, silence_id), timeout=timedelta(seconds=20))
                  alpha.succeed(api_request(host, "alerts", alert("Silenced")))
                  alpha.succeed(api_request(host, "alerts", alert("Initial")))
                  alpha.succeed(api_request(host, "alerts?filter=alertname%3DSilenced")
                                + f" | jq -e '.[0].status.silencedBy | index(\"{silence_id}\")'")
              alpha.wait_until_succeeds("grep -q 'Initial' ${state}/notifications.jsonl", timeout=timedelta(seconds=30))
              sender, = [entry for entry in notifications() if entry["alert"] == "Initial"]
              sender_machine = next(name for name in addresses if addresses[name] == sender["source"])

          with subtest("all three deployments restart their replica while the API serves"):
              before = {name: invocation(machine) for name, machine in members.items()}
              withdrawn = set()
              for name, machine in members.items():
                  # Alpha already runs the changed configuration.
                  generation = "" if name == "alpha" else "/specialisation/changed"
                  machine.succeed(
                      "systemd-run --no-block --unit=alertmanager-roll --property=Type=oneshot "
                      "--property=RemainAfterExit=yes --property=TimeoutStartSec=175s "
                      f"/run/booted-system{generation}/bin/switch-to-configuration test"
                  )

              def during_roll(_last_try):
                  states = [
                      machine.succeed("systemctl show -p ActiveState --value alertmanager-roll.service").strip()
                      for machine in members.values()
                  ]
                  assert all(state in ("inactive", "activating", "active") for state in states), states
                  published = published_addresses()
                  assert published <= all_addresses and len(published) >= 2, published
                  withdrawn.update(all_addresses - published)
                  alpha.succeed(api_request(cluster, "alerts", alert("Silenced")), read_silence(cluster, silence_id))
                  return all(state == "active" for state in states)

              retry(during_roll, timeout=timedelta(seconds=175))
              assert withdrawn == all_addresses, withdrawn
              assert all(invocation(machine) != before[name] for name, machine in members.items())
              wait_dns(all_addresses)
              wait_cluster(hosts.values())

          with subtest("the remaining replicas retain silences and notification history"):
              members[sender_machine].succeed("systemctl stop alertmanager.service", timeout=timedelta(seconds=60))
              survivors = [host for name, host in hosts.items() if name != sender_machine]
              wait_dns(all_addresses - {addresses[sender_machine]})
              wait_cluster(survivors)
              for host in survivors:
                  alpha.succeed(read_silence(host, silence_id))
                  for name in ("Initial", "Silenced", "Survivors"):
                      alpha.succeed(api_request(host, "alerts", alert(name)))
              alpha.wait_until_succeeds("grep -q 'Survivors' ${state}/notifications.jsonl", timeout=timedelta(seconds=30))
              # With two survivors, the second sender's default peer delay is 15 seconds.
              time.sleep(17)
              assert sorted(entry["alert"] for entry in notifications()) == ["Initial", "Survivors"]
        '';
    });
  };
}
