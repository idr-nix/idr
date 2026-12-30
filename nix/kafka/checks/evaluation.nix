top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
    machine = name: modules:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {inherit (top) inputs;};
        modules =
          [
            {
              imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd telemetry;};
              boot.loader.grub.enable = false;
              fileSystems."/" = {
                device = "none";
                fsType = "tmpfs";
              };
              networking.hostName = name;
              system.stateVersion = "26.11";
              idr.mesh = {
                enable = true;
                etcd.main = {
                  ipv6Prefix = "fd00:1234:5678";
                  endpoint = "http://main.etcd.internal:1023";
                  username = "mesh";
                  password.exec = "printf mesh";
                };
              };
            }
          ]
          ++ modules;
      }).config;

    kafkaId = "4b61666b6101";
    clientId = "4b61666b6102";
    clusterId = "kQMBc5tiRbisTBRjHmF4FQ";
    broker = extra: {
      system.services.kafka = {
        imports = [top.self.modules.service.kafka extra];
        idr.mesh.id = kafkaId;
        idr.kafka.clusterId = clusterId;
      };
    };
    replica = node: {
      idr.dataDirs.default.path = "/persist/kafka";
      idr.kafka.replicas = {
        enable = true;
        psk.exec = "printf replicas";
        nodes = {
          alpha = 1;
          beta = 2;
          gamma = 3;
        };
        inherit node;
        bootstrapNode = "alpha";
      };
    };
    rack = {
      path = "/run/test-secrets/rack";
      group = "root";
      restartTarget = "rack-restart.target";
      reloadTarget = "rack-reload.target";
    };
    single = machine "single" [(broker {})];
    local = machine "local" [
      {
        idr.network.namespaces.events = {};
        system.services.lag = {
          imports = [top.self.modules.service.kminion];
          idr.network.join = "events";
          idr.kminion.settings = {
            kafka = {
              brokers = ["broker.example.test:9093"];
              sasl = {
                enabled = true;
                username = "lag";
                password = rack;
              };
              tls = {
                enabled = true;
                certFilepath = "/run/test-cert";
                keyFilepath = rack // {path = "/run/test-key";};
              };
            };
            exporter = {
              host = "::1";
              port = 9181;
              namespace = "orders";
            };
          };
        };
      }
    ];
    lag = local.system.services.lag;
    lagUnit = local.systemd.services.lag;
    auto = machine "auto" [
      (broker {
        idr.dataDirs.default.path = "/persist/kafka";
        idr.kafka.replicas = {
          enable = true;
          psk.exec = "printf replicas";
          controllers = 3;
        };
        idr.kafka.topics.expanded = {
          partitions = 1;
          replicationFactor = 4;
        };
      })
    ];
    mixed = machine "mixed" [
      (broker {
        imports = [(replica "beta")];
        idr.kafka.replicas.controllers = 3;
      })
    ];
    # A client service, and the module that it gives the brokers.
    client = id: port:
      machine "client" [
        {
          system.services.tempo = {
            imports = [top.self.modules.service.kafka-client];
            idr.mesh.id = id;
            process.argv = [(lib.getExe' pkgs.coreutils "true")];
            idr.kafkaClients.${kafkaId} = {
              psk.exec = "printf client";
              inherit port;
              topics.orders = {
                partitions = 3;
                config = {
                  "retention.ms" = 3600000;
                  "cleanup.policy" = ["compact" "delete"];
                };
              };
              acls.write = {
                resource = {
                  type = "TOPIC";
                  name = "orders";
                };
                operations = ["WRITE" "DESCRIBE"];
              };
            };
          };
        }
      ];
    clientModule = id: port: (client id port).system.services.tempo.idr.kafkaClients.${kafkaId}.module;
    alpha = machine "alpha" [
      (broker {
        imports = [(replica "alpha")];
        idr.kafka = {
          port = 19092;
          controllerPort = 19093;
          settings."log.retention.hours" = 72;
        };
      })
      {system.services.kafka.imports = [(clientModule clientId 19092)];}
    ];
    beta = machine "beta" [
      (broker {
        imports = [(replica "beta")];
        idr.kafka.settings = {
          "broker.rack" = rack;
          "super.users" = ["User:4b61666b6109"];
        };
      })
    ];
    wrong = machine "wrong" [
      (broker {
        imports = [(replica "delta")];
        idr.dataDirs = lib.mkForce {};
        idr.kafka = {
          port = 9093;
          settings."advertised.listeners" = "PLAINTEXT://localhost:9092";
          replicas.nodes.beta = lib.mkForce 1;
          replicas.bootstrapNode = lib.mkForce "wrong";
          topics = {
            "a.b".partitions = 1;
            a_b.partitions = 1;
            __consumer_offsets.partitions = 1;
            wide = {
              partitions = 1;
              replicationFactor = 4;
            };
            single = {
              partitions = 1;
              replicationFactor = 1;
            };
            unsafe = {
              partitions = 1;
              replicationFactor = 2;
              config."min.insync.replicas" = 3;
            };
          };
          acls.stranger = {
            principal = "User:999999999999";
            resource = {
              type = "CLUSTER";
              name = "kafka-cluster";
            };
            operations = ["DESCRIBE"];
          };
        };
      })
      {
        system.services.lag = {
          imports = [top.self.modules.service.kminion];
          idr.network.placement = "root";
          idr.kminion.settings.kafka.sasl.password = "plaintext";
        };
      }
    ];
    # The client reaches another port; its module is imported elsewhere too.
    mismatch = machine "mismatch" [
      (broker {
        imports = [(clientModule clientId 9092)];
        idr.kafka.port = 19092;
      })
      {
        system.services.other = {
          imports = [top.self.modules.service.mesh (clientModule clientId 9092)];
          idr.mesh.id = "4b61666b6109";
          process.argv = [(lib.getExe' pkgs.coreutils "true")];
        };
      }
    ];
    service = machine: machine.system.services.kafka;
    mesh = machine: (service machine).idr.mesh;
    settings = machine: (service machine).idr.kafka.settings;
    unit = machine: machine.systemd.services.kafka.serviceConfig;
    properties = machine: (service machine).configData."server.properties".source;
    parameters = machine: lib.elemAt (mesh machine).healthChecks.kafka.exec 2;
    failed = machine: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) machine.assertions);
    refuses = machine: message: lib.any (lib.hasInfix message) (failed machine);
    tcp = port: {
      proto = "tcp";
      inherit port;
    };
  in {
    checks.kafka-evaluation = assert failed single == [];
    assert failed local == [];
    assert lag.idr.telemetry.metrics.kminion.tcp.address == "::1";
    assert lag.idr.telemetry.metrics.kminion.tcp.port == 9181;
    assert lib.hasInfix "orders_exporter_up" lag.idr.telemetry.alerts.idr-kminion.rules.IdrKMinionIncomplete.expr;
    assert lagUnit.serviceConfig.DynamicUser;
    assert lib.any (lib.hasSuffix ":/run/test-key") lagUnit.serviceConfig.LoadCredential;
    assert lib.any (lib.hasSuffix ":/run/test-secrets/rack") lagUnit.serviceConfig.LoadCredential;
    assert lag.idr.secrets-restarts == [rack.restartTarget];
    assert refuses wrong "Give KMinion lag a mesh ID";
    assert refuses wrong "settings.kafka.brokers";
    assert refuses wrong "Use runtime secrets for KMinion";
    assert failed alpha == [];
    assert failed auto == [];
    assert (mesh auto).instanceName.generate;
    assert refuses mixed "assigns node IDs automatically";
    assert failed beta == [];
    assert failed (client clientId 19092) == [];
    assert (mesh single).peers == {} && (service single).idr.network.published == [];
    assert !(mesh single).rolling.enable;
    assert (settings single)."default.replication.factor" == 1 && (settings single)."min.insync.replicas" == 1;
    assert (mesh alpha).rolling.enable;
    assert lib.sort lib.lessThan (mesh alpha).shared == ["kafka-access" "kafka-genesis"];
    assert (mesh alpha).leases == ["kafka-access"] && (mesh alpha).units == ["access"];
    assert (service alpha).idr.kafka.topics.orders.partitions == 3;
    assert (service alpha).idr.kafka.acls."${clientId}/write".principal == "User:${clientId}";
    assert (service alpha).idr.telemetry.labels.kafka_cluster == clusterId;
    assert (service alpha).idr.telemetry.metrics.access.file == "/run/kafka-kafka-access/access.prom";
    assert (service alpha).idr.telemetry.alerts.idr-kafka-kafka.rules ? IdrKafkaTopicRefused;
    assert alpha.systemd.services.kafka-access.serviceConfig.DynamicUser;
    assert lib.hasSuffix "/share/java/idr-kafka.jar" alpha.systemd.services.kafka.environment.CLASSPATH;
    assert lib.any (argument: lib.hasPrefix "+" argument && lib.hasInfix " propose " argument) (unit alpha).ExecStartPre;
    assert !lib.any (lib.hasInfix " propose ") (unit beta).ExecStartPre;
    assert (mesh alpha).peers.${kafkaId}.activeInbound == [(tcp 19092) (tcp 19093)];
    assert (mesh alpha).peers.${clientId}.activeInbound == [(tcp 19092)];
    assert (service alpha).idr.kafka.bootstrapServers == "${kafkaId}.mesh:19092";
    assert (client clientId 19092).system.services.tempo.idr.mesh.peers.${kafkaId}.psk.source.exec == "printf client";
    assert (client clientId 19092).system.services.tempo.idr.mesh.peers.${kafkaId}.activeInbound == [];
    assert (settings alpha)."default.replication.factor" == 3 && (settings alpha)."min.insync.replicas" == 2;
    assert (settings alpha)."offsets.topic.replication.factor" == 3 && (settings alpha)."transaction.state.log.min.isr" == 2;
    assert (unit alpha).DynamicUser && (unit alpha).NetworkNamespacePath == "/run/idr-mesh-netns/kafka/namespace";
    assert (service alpha).idr.stateDirectories.default == "/var/lib/private/kafka-kafka";
    assert lib.any (mount: mount.what == "/persist/kafka/data") alpha.systemd.mounts;
    assert (service alpha).idr.telemetry.metrics.kafka.tcp.address == "127.0.0.1";
    assert (service beta).idr.secrets-used == [rack];
    assert (service beta).idr.secrets-restarts == [rack.restartTarget];
    assert lib.any (lib.hasSuffix ":/run/test-secrets/rack") (unit beta).LoadCredential;
    assert refuses wrong "needs at least three distinct Kafka node IDs";
    assert refuses wrong "must name this replica";
    assert refuses wrong "must name a replica";
    assert refuses wrong "needs idr.dataDirs.default.path";
    assert refuses wrong "distinct broker and controller ports";
    assert refuses wrong "module-managed properties: advertised.listeners";
    assert refuses wrong "names that Kafka refuses or keeps for itself: __consumer_offsets";
    assert refuses wrong "differ only in dots and underscores";
    assert refuses wrong "more replicas than the 3 brokers: wide";
    assert refuses wrong "need more in-sync replicas than they have: single, unsafe";
    assert refuses wrong "neither its clients nor the brokers: stranger";
    assert refuses mismatch "reaches the brokers on port 9092, but their idr.kafka.port is 19092";
    assert refuses mismatch "which is for the Kafka service ${kafkaId}";
      pkgs.runCommand "kafka-evaluation" {
        nativeBuildInputs = [pkgs.jq];
        checked = lagUnit.restartTriggers;
      } ''
        jq -e '.controllers == 3 and .initialize' ${parameters auto}
        grep -Fx 'controller.listener.names = CONTROLLER' ${properties auto}
        grep -Fx 'node.id = 0' ${properties single}
        grep -Fx 'node.id = 1' ${properties alpha}
        grep -Fx 'node.id = 2' ${properties beta}
        grep -Fx 'controller.quorum.auto.join.enable = true' ${properties alpha}
        grep -Fx 'log.retention.hours = 72' ${properties alpha}
        grep -F 'broker.rack = ''${idr-credentials:/run/credentials/kafka.service:' ${properties beta}
        jq -e '.initialize and .nodeId == 1 and .controllerDns == "${kafkaId}.mesh:19093" and .bootstrap.claim == "/run/idr-mesh/shared/${kafkaId}/kafka-genesis.json"' ${parameters alpha}
        jq -e '.initialize == false and .nodeId == 2 and .bootstrap == null' ${parameters beta}
        grep -Fx 'principal.builder.class = idr.kafka.MeshPrincipalBuilder' ${properties alpha}
        grep -Fx 'idr.mesh.prefix = fd00:1234:5678' ${properties alpha}
        grep -Fx 'authorizer.class.name = org.apache.kafka.metadata.authorizer.StandardAuthorizer' ${properties alpha}
        grep -Fx 'super.users = User:${kafkaId}' ${properties alpha}
        grep -Ex 'super.users = User:(${kafkaId};User:4b61666b6109|4b61666b6109;User:${kafkaId})' ${properties beta}
        jq -e '.topics.orders == {partitions: 3, replicationFactor: 3, config: {"retention.ms": "3600000", "cleanup.policy": "compact,delete"}}' ${(mesh alpha).declarations.kafka-access.file}
        jq -e '[.acls[] | select(.principal == "User:${clientId}" and .resourceName == "orders") | .operation] | sort == ["DESCRIBE", "WRITE"]' ${(mesh alpha).declarations.kafka-access.file}
        touch "$out"
      '';
  };
}
