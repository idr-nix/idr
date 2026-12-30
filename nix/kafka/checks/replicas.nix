top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    kafkaId = "4b61666b6101";
    clusterId = "kQMBc5tiRbisTBRjHmF4FQ";
    check = name: {meshFixture, ...}: let
      strangerId = "4b61666b6103";
      clients = ["app" "stranger"] ++ lib.optional (name == "kafka-replicas") "metrics";
      kcat = lib.getExe (pkgs.kcat.override {
        avro-c = null;
        libserdes = null;
      });
    in {
      inherit name;
      imports = [
        (lib.modules.importApply ../../mesh/checks/fixture.nix {
          inherit top;
          gamma = true;
        })
      ];
      nodeDefaults.virtualisation = {
        memorySize = lib.mkForce 3072;
        # Each Kafka tool starts a JVM, as each broker does.
        cores = lib.mkForce 4;
      };
      nodes = lib.mkMerge [
        (lib.genAttrs ["alpha" "beta" "gamma"] (node: {
          config,
          nodes,
          ...
        }: let
          clientHost =
            if node == "gamma"
            then config
            else nodes.gamma;
          broker = {
            # The modules of the clients, which declare the topic and grants.
            imports = [top.self.modules.service.kafka] ++ map (client: clientHost.system.services.${client}.idr.kafkaClients.${kafkaId}.module) clients;
            idr.mesh.id = kafkaId;
            idr.kafka = {
              inherit clusterId;
              topics.expansion = {
                partitions = 4;
                config."min.cleanable.dirty.ratio" = 0.25;
              };
              replicas = {
                enable = true;
                psk = meshFixture.secret "psk";
                controllers = 3;
              };
            };
            systemd.service.wantedBy = lib.mkIf (!isolated) (lib.mkOverride 900 []);
          };
          isolated = name == "kafka-replicas" && node == "alpha";
          expands = name == "kafka-replicas" && node == "beta";
          # These short-lived JVMs spend most of their time starting.
          heap = "-Xms128m -Xmx512m -XX:TieredStopAtLevel=1";
        in {
          system.services.kafka = lib.recursiveUpdate broker {idr.dataDirs.default.path = "/var/lib/kafka-test";};
          system.switch.enable = lib.mkIf isolated true;
          systemd.services.kafka = {
            environment.KAFKA_HEAP_OPTS = heap;
            # Hold registered controllers back before their brokers start.
            serviceConfig.ExecStartPre = lib.mkIf (name == "kafka-replicas" && !isolated) (lib.mkAfter [
              "${pkgs.writers.writeNu "hold-broker" "while not ('/run/form-quorum' | path exists) { sleep 1sec }"}"
            ]);
          };
          system.services.extra = lib.mkIf expands (lib.recursiveUpdate broker {idr.dataDirs.default.path = "/var/lib/extra-test";});
          systemd.services.extra = lib.mkIf expands {environment.KAFKA_HEAP_OPTS = heap;};
          # Every machine runs Kafka's tools, so that checks run on several at once.
          environment.systemPackages = [pkgs.apacheKafka];
          environment.etc."kafka-test-admin.properties".text = ''
            default.api.timeout.ms=10000
            request.timeout.ms=5000
          '';
        }))
        {
          gamma = {
            system.services = {
              app = {
                imports = [top.self.modules.service.kafka-client];
                idr.kafkaClients.${kafkaId} = {
                  psk.exec = "printf %s ${meshFixture.psk}";
                  topics.roundtrip = {
                    partitions = 1;
                    config."retention.ms" = 3600000;
                  };
                  acls = {
                    roundtrip = {
                      resource = {
                        type = "TOPIC";
                        name = "roundtrip";
                      };
                      operations = ["WRITE" "READ" "DESCRIBE"];
                    };
                    consumers = {
                      resource = {
                        type = "GROUP";
                        name = "console-consumer-";
                        patternType = "PREFIXED";
                      };
                      operations = ["READ"];
                    };
                  };
                };
              };
              metrics = lib.mkIf (name == "kafka-replicas") {
                imports = [top.self.modules.service.kminion];
                idr.mesh.id = "4b61666b6104";
                idr.kafkaClients.${kafkaId} = {
                  psk.exec = "printf %s ${meshFixture.psk}";
                  acls = {
                    topic = {
                      resource = {
                        type = "TOPIC";
                        name = "roundtrip";
                      };
                      operations = ["DESCRIBE" "DESCRIBE_CONFIGS"];
                    };
                    group = {
                      resource = {
                        type = "GROUP";
                        name = "console-consumer-lag";
                      };
                      operations = ["DESCRIBE"];
                    };
                  };
                };
              };
              # A client that no binding names.
              stranger = {
                imports = [
                  (meshFixture.mkService {
                    id = strangerId;
                    peers = [];
                    body = "stranger";
                  })
                  top.self.modules.service.kafka-client
                ];
                idr.kafkaClients.${kafkaId}.psk.exec = "printf %s ${meshFixture.psk}";
              };
            };
            environment.systemPackages = [pkgs.netcat-openbsd];
          };
        }
      ];

      testScript =
        meshFixture.script
        + ''
          import shlex
          import time
          from concurrent.futures import ThreadPoolExecutor

        ''
        + lib.optionalString (name == "kafka-replicas") ''
          def switch_while_waiting(before):
              alpha.succeed("/run/current-system/bin/switch-to-configuration test", timeout=60)
              alpha.succeed("test $(systemctl show kafka -P SubState) = running")
              assert alpha.succeed("systemctl show kafka -P InvocationID") == before
              alpha.succeed("jq -e '.ready == false' /run/idr-mesh-readiness/kafka/status.json")

          with subtest("a switch succeeds while the first broker waits for registrations and then for a quorum"):
              alpha.start()
              alpha.wait_for_unit("idr-etcd-rbac-main.service")
              alpha.wait_for_unit("kafka.service", timeout=120)
              started = alpha.succeed("systemctl show kafka -P InvocationID")
              switch_while_waiting(started)
              alpha.fail("test -e /var/lib/kafka-test/data/meta.properties")
              for machine in (beta, gamma):
                  machine.start()
              for machine in (beta, gamma):
                  machine.succeed("systemctl start --no-block kafka.service")
              state = inside("curl --fail --silent http://127.0.0.1:9404/metrics", "kafka")
              alpha.wait_until_succeeds(
                  f"{state} | grep -E '^kafka_server_raft_state.*(unattached|candidate|prospective|voted)'", timeout=120)
              switch_while_waiting(started)
              for machine in (beta, gamma):
                  machine.succeed("touch /run/form-quorum")
        ''
        + lib.optionalString (name == "kafka-rolling") ''
          # The brokers start with the machines, as at boot, while the mesh
          # comes up.
          start_all()
          for name in ("gamma", "beta", "alpha"):
              members[name].succeed("systemctl start --no-block kafka.service")
        ''
        + ''
          gamma.succeed("systemctl start --no-block stranger.service")
          setup_mesh()

          bootstrap = "${kafkaId}.mesh:9092"
          admin_config = ["--command-config", "/etc/kafka-test-admin.properties"]

          # Steps that wait on different machines, at once.
          def together(*steps):
              with ThreadPoolExecutor(max_workers=len(steps)) as executor:
                  for future in [executor.submit(step) for step in steps]:
                      future.result()

          # From the client app, or from the brokers' own workload as a super user.
          def kafka(tool, address, *args, service="app"):
              command = shlex.join([f"kafka-{tool}.sh", "--bootstrap-server", address, *args])
              return inside(f"env KAFKA_HEAP_OPTS='-Xmx192m -XX:TieredStopAtLevel=1' {command}", service)

          def producer(address, value):
              command = kafka("console-producer", address, "--topic", "roundtrip", "--sync",
                              "--producer-property", "acks=all",
                              "--producer-property", "max.block.ms=10000",
                              "--producer-property", "delivery.timeout.ms=18000",
                              "--producer-property", "request.timeout.ms=5000")
              return f"printf '%s\\n' {shlex.quote(value)} | {command}"

          def consumer(address, expected):
              return kafka("console-consumer", address, "--topic", "roundtrip",
                           "--from-beginning", "--max-messages", str(len(expected)),
                           "--timeout-ms", "15000")

          def produce(address, value):
              gamma.succeed(producer(address, value))

          def consume(address, expected):
              actual = gamma.succeed(consumer(address, expected)).splitlines()
              assert actual == expected, actual

          def invocation(machine):
              return machine.succeed("systemctl show -p InvocationID --value kafka.service").strip()

          def phase(machine, state):
              check = f"jq -e --arg state {state} '.phase == $state' /run/idr-mesh-roll/kafka/result.json"
              machine.wait_until_succeeds(check, timeout=45)

          def mesh_ready(count, timeout=45):
              check = f"jq -e '.instances | length == {count}' /run/idr-mesh/peers/${kafkaId}.json"
              gamma.wait_until_succeeds(inside(check, "app"), timeout=timeout)
              dns = inside("getent ahostsv6 ${kafkaId}.mesh", "app")
              gamma.wait_until_succeeds(
                  f"test $({dns} | awk '$2 == \"STREAM\" {{print $1}}' | sort -u | wc -l) -eq {count}",
                  timeout=15,
              )

          status = kafka("metadata-quorum", bootstrap, *admin_config, "describe", "--status", service="kafka")
          voters = f"{status} | sed -n 's/^CurrentVoters:[[:space:]]*//p'"
          def node_id(machine, directory="kafka-test"):
              return int(machine.succeed(f"sed -n 's/^node[.]id=//p' /var/lib/{directory}/data/meta.properties").strip())

          def wait_full_isr(machine=gamma):
              detail = inside(f"${kcat} -b {bootstrap} -m 3 -L -J -t roundtrip", "kafka")
              machine.wait_until_succeeds(detail + " | jq -e '.topics[0].partitions[0].isrs | map(.id) | sort == [1,2,3]'", timeout=30)

          with subtest("the three brokers form one quorum and advertise their own addresses"):
              for machine in members.values():
                  machine.wait_for_unit("kafka.service")
              mesh_ready(3, timeout=120)
              addresses = {
                  name: machine.succeed(
                      "ip -n idr-mesh-kafka -6 -j addr show dev idr-mesh scope global "
                      "| jq -r '.[0].addr_info[] | select(.prefixlen == 128) | .local'"
                  ).strip()
                  for name, machine in members.items()
              }
              assert len(set(addresses.values())) == 3
              ids = {name: node_id(machine) for name, machine in members.items()}
              assert sorted(ids.values()) == [1, 2, 3], ids
              alpha_voter = f"{voters} | jq -er '.[] | select(.id == {ids['alpha']}) | .directoryId'"
              for name, machine in members.items():
                  address = addresses[name]
                  label = machine.succeed("jq -r .state /var/lib/kafka-test/instance-name.json").strip()
                  advertised = f"advertised.listeners=PLAINTEXT://[{address}]:9092,CONTROLLER://{label}.${kafkaId}.mesh:9093"
                  machine.succeed(f"grep -Fx {shlex.quote(advertised)} /run/kafka-kafka/server.properties")
                  # The directory is in RAM.
                  assert machine.succeed("ls /run/kafka-kafka").split() == ["server.properties"]
              brokers = {name: f"[{address}]:9092" for name, address in addresses.items()}
              controller = f"nc -6 -z -w 2 {addresses['alpha']} 9093"
              gamma.succeed(inside(controller, "kafka"))
              gamma.fail(inside(controller, "app"))

              def roundtrip():
                  # One broker creates the declared topic.
                  gamma.wait_until_succeeds(kafka("topics", bootstrap, "--describe", "--topic", "roundtrip", *admin_config, service="kafka"), timeout=120)
                  wait_full_isr()
                  produce(brokers["alpha"], "before-stop")
                  consume(brokers["beta"], ["before-stop"])

              def quorum():
                  # The first consumer would otherwise wait while the brokers
                  # create the topic of the group coordinator.
                  alpha.execute(kafka("consumer-groups", bootstrap, *admin_config, "--describe", "--group", "warm-up", service="kafka"))
                  alpha.wait_until_succeeds(f"{voters} | jq -e '[.[].id] | sort == [1,2,3]'", timeout=25)

              together(quorum, roundtrip)

        ''
        + lib.optionalString (name == "kafka-rolling") ''
          messages = ["before-stop"]
          with subtest("simultaneous restart requests proceed by turns while writes continue"):
              before = {name: invocation(machine) for name, machine in members.items()}
              alpha.succeed("systemctl restart --no-block kafka.service")
              phase(alpha, "draining")
              for machine in (beta, gamma):
                  machine.succeed("systemctl restart --no-block kafka.service")
              for name in ("beta", "gamma"):
                  phase(members[name], "waiting")
                  assert invocation(members[name]) == before[name]
              deadline = time.monotonic() + 180
              index = 0
              while time.monotonic() < deadline:
                  message = f"rolling-{index}"
                  produce(bootstrap, message)
                  messages.append(message)
                  if all(invocation(machine) != before[name] for name, machine in members.items()):
                      break
                  index += 1
              else:
                  raise AssertionError("not all replicas started a replacement invocation")

              # Every write is there while the last broker comes back.
              def read():
                  consume(bootstrap, messages)
                  phase(gamma, "ready")

              together(read, lambda: phase(alpha, "ready"), lambda: phase(beta, "ready"))
              mesh_ready(3)
              wait_full_isr()
        ''
        + lib.optionalString (name == "kafka-replicas") ''
          with subtest("the brokers keep the declared topic and grants, and a client that no binding names reaches nothing"):
              metrics = "/run/kafka-kafka-access/access.prom"

              def holder():
                  deadline = time.monotonic() + 60
                  while time.monotonic() < deadline:
                      found = [name for name, machine in members.items()
                               if machine.execute(f"grep -qx 'idr_kafka_access_holder 1' {metrics}")[0] == 0]
                      if len(found) == 1:
                          return members[found[0]]
                      time.sleep(1)
                  raise AssertionError("not one broker holds the lease")

              # Both reach the brokers; only the declared client sees the topic.
              listed = {
                  service: kafka("topics", bootstrap, "--list", *admin_config, service=service)
                  for service in ("app", "stranger")
              }
              assert "roundtrip" not in gamma.wait_until_succeeds(listed["stranger"], timeout=60).split()

              # A binding made by hand goes, while gamma checks the declared ones.
              def by_hand():
                  acls = ["--bootstrap-server", bootstrap, *admin_config, "--topic", "roundtrip",
                          "--allow-principal", "User:${strangerId}", "--operation", "Describe"]
                  alpha.succeed(inside(shlex.join(["kafka-acls.sh", "--add", *acls]), "kafka"))
                  listing = inside(shlex.join(["kafka-acls.sh", "--list", "--bootstrap-server", bootstrap, *admin_config,
                                               "--principal", "User:${strangerId}"]), "kafka")
                  alpha.wait_until_succeeds(f"test \"$({listing} | grep -ci describe)\" = 0", timeout=60)

              # So does an override, but not the throttle of a reassignment.
              throttle = "leader.replication.throttled.replicas=0:1"

              def override():
                  beta.succeed(kafka("configs", bootstrap, "--alter", "--entity-type", "topics", "--entity-name", "roundtrip",
                                     "--add-config", f"max.message.bytes=2000000,{throttle}", *admin_config, service="kafka"))

              def declared():
                  assert "roundtrip" in gamma.succeed(listed["app"]).split()
                  configs = kafka("configs", bootstrap, "--describe", "--entity-type", "topics",
                                  "--entity-name", "roundtrip", *admin_config, service="kafka")
                  gamma.wait_until_succeeds(
                      f"test \"$({configs} | sed -n 's/^  \\(.*\\) sensitive=.*/\\1/p' | sort | xargs)\" = '{throttle} retention.ms=3600000'",
                      timeout=60)

              together(by_hand, override, declared)
              # Kafka reports a float in another form than the declaration has.
              for machine in members.values():
                  machine.fail("journalctl -u kafka-access | grep -F 'update min.cleanable.dirty.ratio'")
              holder().wait_until_succeeds(f"grep -Eqx 'idr_kafka_access_applied_time_seconds [1-9][0-9]*' {metrics}", timeout=30)

          group = inside(f"timeout 20 ${kcat} -b {bootstrap} -q -c 1 -X auto.offset.reset=earliest -G console-consumer-lag roundtrip")
          scrape = inside("curl -fsS --max-time 8 http://127.0.0.1:8080/metrics", "metrics")

          def lag_is(expected):
              rc, body = gamma.execute(scrape)
              metric = 'kminion_kafka_consumer_group_topic_lag{group_id="console-consumer-lag",topic_name="roundtrip"}'
              return (rc == 0 and 'kminion_exporter_up{version="${pkgs.kminion.version}"} 1' in body.splitlines()
                      and f"{metric} {expected}" in body.splitlines()
                      and "kminion_kafka_consumer_group_topic_partition_lag{" not in body)

          with subtest("KMinion sees the group's committed offset with read-only grants"):
              gamma.succeed("systemd-analyze security --no-pager --threshold=15 metrics.service")
              assert gamma.succeed(group).strip() == "before-stop"
              retry(lambda _: lag_is(0), timeout_seconds=30)

          with subtest("a stopped bootstrap broker leaves a quorum and rejoins on empty storage"):
              # The voters keep alpha's old directory until it rejoins with a new one.
              voter = {}
              together(
                  lambda: voter.setdefault("old", gamma.wait_until_succeeds(alpha_voter, timeout=30).strip()),
                  lambda: alpha.succeed("systemctl stop kafka.service"),
              )
              mesh_ready(2)
              produce(brokers["beta"], "while-stopped")
              messages = ["before-stop", "while-stopped"]
              # The agent retains the registration across broker stops.
              alpha.succeed("find /var/lib/kafka-test/data -mindepth 1 -delete",
                            "systemctl stop idr-mesh-agent",
                            "rm /var/lib/idr-mesh-agent/kafka/instance-id",
                            "systemctl start idr-mesh-agent")
              # Finish address reassignment before starting the broker. The mesh
              # restarts an active broker when its advertised address changes.
              wait_registered(alpha, "kafka")
              alpha.succeed("systemctl start --no-block kafka.service")
              # Read while alpha starts without its data.
              consume(brokers["gamma"], messages)
              mesh_ready(3)

              moved = alpha.succeed("ip -n idr-mesh-kafka -j -6 addr show dev idr-mesh scope global | jq -r '.[0].addr_info[] | select(.prefixlen == 128) | .local'").strip()
              assert moved and moved != addresses["alpha"]
              brokers["alpha"] = f"[{moved}]:9092"

              def rejoined():
                  alpha.wait_until_succeeds(f"{alpha_voter} | grep -Ev '^{shlex.quote(voter['old'])}$'", timeout=25)
                  wait_full_isr(alpha)

              together(rejoined, lambda: consume(brokers["alpha"], messages))
              assert node_id(alpha) == ids["alpha"]

          with subtest("KMinion sees one message of lag and the group catching up"):
              retry(lambda _: lag_is(1), timeout_seconds=30)
              assert gamma.succeed(group).strip() == "while-stopped"
              retry(lambda _: lag_is(0), timeout_seconds=30)

          with subtest("a topic with more partitions than declared stays as it is, and its metric tells"):
              gamma.succeed(kafka("topics", bootstrap, "--alter", "--topic", "roundtrip", "--partitions", "2",
                                  *admin_config, service="kafka"))
              holder().wait_until_succeeds(f"grep -Fqx 'idr_kafka_access_topic_refused{{topic=\"roundtrip\"}} 1' {metrics}", timeout=60)

          with subtest("a fourth instance joins as a broker only"):
              stream = f"${kcat} -b {bootstrap} -t expansion"
              for partition in range(4):
                  gamma.succeed(f"echo record-{partition} | " + inside(f"{stream} -P -p {partition} -X acks=all", "kafka"))
              beta.succeed("systemctl start extra.service")
              mesh_ready(4, timeout=120)
              assert node_id(beta, "extra-test") == 4
              beta.succeed("grep -Fx process.roles=broker /run/kafka-extra/server.properties")
              gamma.succeed(f"{voters} | jq -e '[.[].id] | sort == [1,2,3]'")
              extra = beta.succeed("ip -n idr-mesh-extra -j -6 addr show dev idr-mesh scope global | jq -r '.[0].addr_info[] | select(.prefixlen == 128) | .local'").strip()
              consume(f"[{extra}]:9092", messages)
              registry = "/run/idr-mesh/shared/${kafkaId}/kafka-genesis.json"
              gamma.wait_until_succeeds(inside(f"jq -e '(.value.members | length) == 4 and .value.rebalance == null' {registry}", "kafka"), timeout=100)
              detail = json.loads(gamma.succeed(inside(f"{stream} -L -J", "kafka")))["topics"][0]["partitions"]
              replicas = [{r["id"] for r in p["replicas"]} for p in detail]
              assert len(detail) == 4 and all(len(ids) == 3 and ids == {r["id"] for r in p["isrs"]} for ids, p in zip(replicas, detail)), detail
              assert all(sum(i in ids for ids in replicas) == 3 for i in range(1, 5)), detail
              records = gamma.succeed(inside(f"timeout 20 {stream} -C -o beginning -c 4 -q", "kafka"))
              assert sorted(records.splitlines()) == [f"record-{p}" for p in range(4)]
        '';
    };
  in {
    checks = lib.genAttrs ["kafka-replicas" "kafka-rolling"] (name: pkgs.testers.runNixOSTest (check name));
  };
}
