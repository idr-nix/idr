top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
    tempoId = "7e3900000001";
    backendId = "7e3900000002";
    kafkaId = "4b61666b6101";
    s3Id = "5e5e00000001";
    # The definitions with which the check's client sends spans over OTLP.
    protos = pkgs.runCommand "opentelemetry-proto" {} "cp -r ${pkgs.tempo.src}/opentelemetry-proto $out";
  in {
    checks.tempo-replicas = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      client = meshFixture.instances.alpha.id;
      psk = meshFixture.secret "psk";
      tcp = port: {
        proto = "tcp";
        inherit port;
      };
    in {
      name = "tempo-replicas";
      imports = [
        (lib.modules.importApply ../../mesh/checks/fixture.nix {
          inherit top;
          gamma = true;
        })
      ];
      defaults.imports = [top.self.modules.nixos.telemetry];
      # Keep the broker and memberlist logs in the journal without
      # forwarding each request to the VM's serial console.
      defaults.services.journald.settings.Journal.MaxLevelConsole = lib.mkForce "warning";
      # Let the live stores reach the brokers before the group grants.
      defaults.systemd.services.kafka-access.unitConfig.ConditionPathExists = "/run/allow-access";
      nodeDefaults.virtualisation.memorySize = lib.mkForce 3072;
      nodes = lib.mkMerge [
        (lib.mapAttrs (node: _: {config, ...}: {
            system.services.kafka = {
              # What the replicas and the backend declare for the brokers.
              imports = [top.self.modules.service.kafka config.system.services.traces.idr.tempo.replicas.kafka.module];
              idr.mesh.id = kafkaId;
              idr.dataDirs.default.path = "/var/lib/kafka-test";
              idr.kafka = {
                clusterId = "kQMBc5tiRbisTBRjHmF4FQ";
                replicas = {
                  enable = true;
                  inherit psk node;
                  nodes = {
                    alpha = 1;
                    beta = 2;
                    gamma = 3;
                  };
                  bootstrapNode = "alpha";
                };
              };
              systemd.service.wantedBy = lib.mkOverride 900 [];
            };
            systemd.services.kafka.environment.KAFKA_HEAP_OPTS = "-Xms128m -Xmx512m";

            system.services.traces = {config, ...}: {
              imports = [top.self.modules.service.tempo];
              idr.mesh = {
                id = tempoId;
                peers = {
                  ${s3Id} = {inherit psk;};
                  ${client} = {
                    inherit psk;
                    inbound = {
                      http = tcp 3200;
                      otlp = tcp 4317;
                    };
                  };
                };
              };
              idr.secrets.s3.exec = "printf %s public-test-secret";
              idr.tempo = {
                replicas = {
                  enable = true;
                  inherit backendId psk;
                  kafka = {
                    id = kafkaId;
                    psk.exec = "printf %s ${meshFixture.psk}";
                  };
                };
                settings = {
                  storage.trace = {
                    backend = "s3";
                    s3 = {
                      endpoint = "${s3Id}.mesh:7070";
                      bucket = "traces";
                      region = "us-east-1";
                      insecure = true;
                      forcepathstyle = true;
                      access_key = "public-test-access";
                      secret_key = config.idr.secrets.s3;
                    };
                    # The queriers find new blocks within seconds.
                    blocklist_poll = "5s";
                  };
                  # The block-builder writes the spans to blocks within seconds.
                  block_builder.consume_cycle_duration = "5s";
                };
              };
              services.backend = {
                idr.mesh.peers.${s3Id} = {inherit psk;};
              };
            };
            specialisation.rolling.configuration.system.services.traces.idr.tempo.settings = {
              server.log_level = "warn";
              # A redaction reaches traces once the live-stores have dropped
              # them, and blocks that are being compacted after a delay.
              live_store = {
                complete_block_timeout = "30s";
                flush_op_timeout = "5s";
              };
              backend_scheduler = {
                maintenance_interval = "5s";
                provider.redaction.rescan_delay = "5s";
              };
            };
          })
          meshFixture.instances)
        {
          alpha = {
            system.services = {
              app.idr.mesh.peers.${tempoId}.psk = psk;
              s3 = lib.modules.importApply ../../testing/s3.nix {
                inherit top psk;
                meshId = s3Id;
                buckets = ["traces"];
                clients = [tempoId backendId];
              };
            };
            environment.systemPackages = [pkgs.pkgsLinux.apacheKafka pkgs.pkgsLinux.grpcurl top.self.packages.${system}.idr-tempo];
          };
        }
      ];

      testScript =
        meshFixture.script
        + ''
          import base64
          import shlex
          import time

          invocation = "systemctl show --property=InvocationID --value traces.service"

          with subtest("a switch succeeds while the first replica waits for Kafka"):
              alpha.start()
              alpha.wait_for_unit("multi-user.target", timeout=120)
              waiting = (
                  "test $(systemctl show traces -P SubState) = running && "
                  "test $(systemctl show traces-live-store -P SubState) = running && "
                  "jq -e '.ready == false' /run/idr-mesh-readiness/traces/status.json"
              )
              invocations = "systemctl show --property=InvocationID --value traces.service traces-live-store.service"
              alpha.wait_until_succeeds(waiting, timeout=60)
              first = alpha.succeed(invocation)
              started = alpha.succeed(invocations)
              alpha.succeed("/run/current-system/bin/switch-to-configuration test", timeout=60)
              alpha.succeed(waiting)
              assert alpha.succeed(invocations) == started

          setup_mesh()
          for name in ("gamma", "beta", "alpha"):
              members[name].succeed("systemctl start --no-block kafka.service")

          tempo = "${tempoId}.mesh"
          curl = "curl --noproxy '*' --globoff --fail --silent --show-error --connect-timeout 2 --max-time 5"
          with subtest("live stores wait for Kafka group access and recover in place"):
              alpha.wait_until_succeeds(
                  "test $(journalctl -u traces-live-store --no-pager -o cat | grep -c GROUP_AUTHORIZATION_FAILED) -gt 10",
                  timeout=150,
              )
              alpha.fail(inside(f"{curl} http://127.0.0.1:3103/ready", "traces"))
              readers = {name: m.succeed("systemctl show -P InvocationID traces-live-store") for name, m in members.items()}
              for m in members.values():
                  m.succeed("touch /run/allow-access", "systemctl start --no-block kafka-access.service")
              for name, m in members.items():
                  metrics = inside(f"{curl} http://127.0.0.1:3103/metrics", "traces")
                  m.wait_until_succeeds(metrics + " | grep '^tempo_live_store_partition_owned{.*} 1$'", timeout=90)
                  assert m.succeed("systemctl show -P InvocationID traces-live-store") == readers[name]

          export = (
              "grpcurl -plaintext -max-time 5 -import-path ${protos} "
              "-proto opentelemetry/proto/collector/trace/v1/trace_service.proto "
              "-H 'x-scope-orgid: replicas' -d @ "
          )

          def push(number, host=tempo):
              now = time.time_ns()
              request = {"resourceSpans": [{
                  "resource": {"attributes": [{"key": "service.name", "value": {"stringValue": "replicas"}}]},
                  "scopeSpans": [{"spans": [{
                      "traceId": base64.b64encode(number.to_bytes(16, "big")).decode(),
                      "spanId": base64.b64encode(number.to_bytes(8, "big")).decode(),
                      "name": f"span-{number}",
                      "startTimeUnixNano": str(now - 10**7),
                      "endTimeUnixNano": str(now),
                  }]}],
              }]}
              command = inside(f"{export} {host}:4317 opentelemetry.proto.collector.trace.v1.TraceService/Export")
              return f"printf %s {shlex.quote(json.dumps(request))} | {command}"

          def found(number, host=tempo, mode="all"):
              query = f"{curl} -H 'X-Scope-OrgID: replicas' 'http://{host}:3200/api/traces/{number:032x}?mode={mode}'"
              return inside(query) + f" | grep -Fq '\"span-{number}\"'"

          def ready_addresses():
              raw = alpha.succeed(inside(f"getent ahostsv6 {tempo}"))
              return {line.split()[0] for line in raw.splitlines()}

          def wait_ready(count, timeout=60):
              alpha.wait_until_succeeds(inside(f"getent ahostsv6 {tempo}") + f" | awk '{{print $1}}' | sort -u | wc -l | grep -Fx {count}", timeout=timeout)

          def replica_address(machine):
              command = inside("ip -j -6 address show dev idr-mesh scope global", "traces")
              info = json.loads(machine.succeed(command))[0]["addr_info"]
              return "[" + next(entry["local"] for entry in info if entry.get("prefixlen") == 128) + "]"

          def live_stores(machine, count):
              metrics = inside(f"{curl} http://127.0.0.1:3104/metrics", "traces")
              sample = f'^tempo_ring_members\\{{name="live-store",state="ACTIVE"\\}} {count}$'
              machine.wait_until_succeeds(f"{metrics} | grep -Eq {shlex.quote(sample)}", timeout=60)

          def owner(candidates=members):
              owners = [
                  name for name in candidates
                  if members[name].execute("systemctl is-active --quiet idr-mesh-active@traces-backend.target")[0] == 0
              ]
              assert len(owners) <= 1, owners
              return owners[0] if owners else None

          def wait_owner(candidates):
              deadline = time.monotonic() + 60
              while (name := owner(candidates)) is None:
                  assert time.monotonic() < deadline, "no backend owner among " + ", ".join(candidates)
                  time.sleep(1)
              members[name].wait_for_unit("traces-backend-block-builder.service", timeout=60)
              return name

          with subtest("three replicas start cold, form one ring and elect one backend"):
              for machine in members.values():
                  wait_registered(machine, "traces")
              wait_ready(3, timeout=150)
              assert alpha.succeed(invocation) == first
              for machine in members.values():
                  live_stores(machine, 3)
              wait_owner(members)
              alpha.wait_until_succeeds(push(1), timeout=30)
              endpoints = {name: replica_address(machine) for name, machine in members.items()}
              topic = inside(
                  "env KAFKA_HEAP_OPTS=-Xmx192m kafka-topics.sh --bootstrap-server ${kafkaId}.mesh:9092 "
                  "--describe --topic tempo-${tempoId}",
                  "kafka",
              )
              alpha.succeed(f"{topic} | grep -F 'PartitionCount: 1' | grep -F 'ReplicationFactor: 3'")

          with subtest("a trace written through one replica is read through the others and reaches S3"):
              for name in ("beta", "gamma"):
                  alpha.wait_until_succeeds(found(1, endpoints[name]), timeout=30)
              alpha.wait_until_succeeds(push(2, endpoints["beta"]), timeout=30)
              for name in ("alpha", "gamma"):
                  alpha.wait_until_succeeds(found(2, endpoints[name]), timeout=30)
              alpha.wait_until_succeeds("test -n \"$(find -L /var/lib/s3/buckets/traces/replicas -name meta.json -print -quit)\"", timeout=60)
              alpha.wait_until_succeeds(found(2, endpoints["gamma"], "blocks"), timeout=30)

          with subtest("traces stay readable and writable while the backend's machine is cut off"):
              if owner() == "alpha":
                  # Alpha runs etcd and the object store: move the backend.
                  alpha.succeed("systemctl stop idr-mesh-netns@traces-backend.service")
                  wait_owner(("beta", "gamma"))
                  alpha.succeed("systemctl start idr-mesh-netns@traces-backend.service")
              lost = owner()
              survivors = [name for name in members if name != lost]
              members[lost].block()
              backend = wait_owner(survivors)
              wait_ready(2)
              for name in survivors:
                  alpha.wait_until_succeeds(found(2, endpoints[name]), timeout=30)
              alpha.wait_until_succeeds(push(3, endpoints[survivors[0]]), timeout=30)
              alpha.wait_until_succeeds(found(3, endpoints[survivors[1]]), timeout=30)
              flushed = '^tempo_block_builder_flushed_blocks(_total)?\\{tenant="replicas"\\} [1-9]'
              members[backend].wait_until_succeeds(
                  inside(f"{curl} http://127.0.0.1:3102/metrics", "traces-backend") + f" | grep -Eq {shlex.quote(flushed)}",
                  timeout=60,
              )
              members[lost].unblock()
              wait_ready(3)
              live_stores(members[lost], 3)
              builder = "traces-backend-block-builder.service"
              members[lost].wait_until_succeeds(f"test $(systemctl show {builder} -P ActiveState) = inactive", timeout=90)
              members[lost].succeed(f"test $(systemctl show {builder} -P Result) = success")

          with subtest("a rolling deployment keeps ingest and queries working"):
              before ={name: machine.succeed(invocation) for name, machine in members.items()}
              for machine in members.values():
                  machine.succeed(
                      "systemd-run --unit=tempo-switch --property=RemainAfterExit=yes "
                      "/run/booted-system/specialisation/rolling/bin/switch-to-configuration test"
                  )
              deadline = time.monotonic() + 150
              number = 100
              while True:
                  number += 1
                  assert len(ready_addresses()) >= 2
                  alpha.wait_until_succeeds(push(number), timeout=20)
                  alpha.wait_until_succeeds(found(number), timeout=20)
                  states = [machine.succeed("systemctl show -p SubState --value tempo-switch.service").strip() for machine in members.values()]
                  assert "failed" not in states
                  if states == ["exited"] * 3:
                      break
                  assert time.monotonic() < deadline, states
                  time.sleep(2)
              assert number > 101
              wait_ready(3)
              for name, machine in members.items():
                  assert machine.succeed(invocation) != before[name]
                  machine.succeed("jq -e '.server.log_level == \"warn\"' /run/tempo-traces/config.json")
              alpha.succeed(found(1))

          with subtest("a redaction that a backend restart ends early is noticed, and a second one removes the trace"):
              redact = "idr-tempo traces redact --tenant replicas"
              recent = alpha.fail(f"{redact} {number:x} 2>&1")
              assert "among the recent traces of" in recent and "Nothing was submitted" in recent, recent
              alpha.wait_until_fails(found(2, mode="ingesters"), timeout=60)
              alpha.fail(f"{redact}:other 2")
              for option in ("--no-block", ""):
                  for machine in members.values():
                      machine.succeed(f"systemctl stop {option} traces-backend-worker.service")
              alpha.succeed(f"systemd-run --unit=redaction --setenv=PATH -- {redact} --timeout 10sec 2")
              alpha.wait_until_succeeds("journalctl --unit=redaction | grep -F 'took the redaction'", timeout=15)
              members[wait_owner(members)].succeed("systemctl restart traces-backend.service")
              for machine in members.values():
                  machine.succeed("systemctl start --no-block traces-backend-worker.service")
              alpha.wait_until_succeeds("systemctl is-failed redaction.service", timeout=60)
              alpha.succeed(f"journalctl --unit=redaction | grep -F '{2:032x}: still in the object storage'")
              repeated = alpha.succeed(f"{redact} 2")
              assert "took the redaction" in repeated, repeated
              wait_ready(3)
              alpha.fail(found(2))
              alpha.succeed(found(1))
              members[wait_owner(members)].succeed("systemctl stop traces-backend-block-builder.service")
              waiting = alpha.fail(f"{redact} --timeout 5sec fff 2>&1")
              assert "can still wait in Kafka" in waiting, waiting
        '';
    });
  };
}
