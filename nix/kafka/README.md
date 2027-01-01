## Kafka

Enable one role on three or more VMs. Use one cluster ID from
`kafka-storage.sh random-uuid` for the entire cluster. The roles declare
their services' mesh IDs in their [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/kafka/flake-module.nix
idr.meta.roles.kafka.kafkaId = "4b61666b6101";

# nix/role/orders/flake-module.nix
idr.meta.roles.orders.ordersId = "0d0e00000001";
```

```nix
# nix/role/kafka/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.kafka;
  cfg = config.idr.roles.${meta.name};
in {
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the Kafka broker";

  config = lib.mkIf cfg.enable {
    # Kafka's own tools, for the commands below.
    environment.systemPackages = [pkgs.apacheKafka];
    system.services."kafka-${meta.id}" = {config, ...}: {
      imports = [top.inputs.idr.modules.service.kafka];
      idr.mesh.id = meta.kafkaId;
      idr.dataDirs.default.path = "/persist/kafka-${meta.id}";
      idr.secrets = {
        replicas = {sopsFile = ./replicas-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      };
      idr.kafka = {
        clusterId = "kQMBc5tiRbisTBRjHmF4FQ";
        replicas = {
          enable = true;
          psk = config.idr.secrets.replicas;
          controllers = 3;
        };
        settings."log.retention.hours" = 72;
      };
    };
  };
}
```

Set `idr.roles.${top.self.idr.meta.roles.kafka.name}.enable = true;` on each
machine. The first three instances to claim Kafka IDs are both brokers and
controllers.
They wait for all three names before forming the KRaft quorum. The unit is
active during that wait, and clients reach the broker once its
[health check](../mesh/README.md#health-checks-and-rolling-restarts) passes. Keep
`controllers`, the cluster ID and both ports fixed. Check the voters on a
broker host, in the brokers' workload, with the brokers' mesh ID as `<id>`.
A client workload is denied.

```console
# nsenter --target "$(systemctl show -P MainPID kafka-<role-id>.service)" --mount --net kafka-metadata-quorum.sh --bootstrap-server <id>.mesh:9092 describe --status
```

Set `idr.dataDirs.default.path` for every replica. Use a directory as above with
the [preset's persistent filesystem](../preset/README.md#persistent-data),
or require a dedicated filesystem to be mounted with
[`idr.dataDirs.default.requiredMount`](../systemd/README.md#data-directories-of-modular-services).
Keep the whole directory, including `instance-name.json`, with that VM.
The mesh stores the assignments in the shared value `kafka-genesis`.
A controller with its name and an empty data directory rejoins the
surviving quorum.

To add a broker, start another VM with the same configuration and fresh
storage. It joins without a controller vote. The broker holding the
`kafka-access` lease moves partition replicas of declared topics to new
brokers in batches. It waits for in-sync replicas and other reassignments,
preserves each topic's replication factor and rack diversity, and balances
replica counts per topic. Internal, undeclared and refused topics stay
where they are. This can copy substantial data. For manual placement,
set `idr.kafka.replicas.rebalance = false;` before adding brokers.

Once the new IDs appear in `kafka-genesis`, its `rebalance` field is
present only while the expansion is pending. Check from a broker host:

```console
# nsenter --target "$(systemctl show -P MainPID kafka-<role-id>.service)" --mount cat /run/idr-mesh/shared/<id>/kafka-genesis.json
```

To retire a broker-only VM, wait for expansion to finish, reassign
its partitions away, stop it and unregister its ID, here 4, in the brokers'
workload:

```console
# nsenter --target "$(systemctl show -P MainPID kafka-<role-id>.service)" --mount --net kafka-cluster.sh unregister --bootstrap-server <id>.mesh:9092 --id 4
```

IDs remain reserved. The brokers keep the throttle of a reassignment that
you limit with `--throttle`: run `kafka-reassign-partitions.sh --verify`
afterwards to remove it. To replace a controller, stop the original and
preserve its identity. A fresh name adds a broker and cannot replace a lost
voter.

For explicit assignments instead, replace `controllers` in the role
with the shared assignment and each machine's name. The designated
broker starts the quorum and the others join it as controllers.
Keep the assignment mode for the life of the cluster.

```nix
# nix/role/kafka/nixos-module.nix, in the role's let, with the machine's config
node = config.networking.hostName;

# In the kafka service
idr.kafka.replicas = {
  inherit node;
  nodes = {alpha = 1; beta = 2; gamma = 3;};
  bootstrapNode = "alpha";
};
```

Topic defaults, including the replication factors of the internal topics,
suit three brokers. With producer `acks=all`, a topic at the defaults still
accepts writes with one broker offline. A change to `idr.kafka.settings` or
its secrets takes effect on restart. A rolling restart waits until the
returning controller is in the quorum again and its broker is in sync on its
partitions. Only then does the next broker restart.

Kafka stores `min.insync.replicas` in the cluster when the cluster forms, so
a later change in the settings alone has no effect. Change it there and
also in the brokers' workload:

```console
# nsenter --target "$(systemctl show -P MainPID kafka-<role-id>.service)" --mount --net kafka-configs.sh --bootstrap-server <id>.mesh:9092 --alter --entity-type brokers --entity-default --add-config min.insync.replicas=2
```

### Clients, topics and ACLs

A client service declares the brokers with the topics and the ACL bindings
that it needs. The Kafka role imports the module of that declaration from
the client's machine. Kafka's own formats name them: topic-level
configuration keys, and the resource types, operations and pattern types of
ACL bindings. The principal is this service's own by default. The client
treats the brokers as a [mesh dependency](../mesh/README.md#health-checks-and-rolling-restarts)
that any ready broker satisfies.

```nix
# nix/role/orders/nixos-module.nix, in the role's config
system.services."orders-${meta.id}" = {config, ...}: let
  inherit (top.self.idr.meta.roles.kafka) kafkaId;
in {
  imports = [top.inputs.idr.modules.service.kafka-client];
  idr.mesh.id = meta.ordersId;
  idr.kafkaClients.${kafkaId} = {
    psk = {sopsFile = ./kafka-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
    topics.orders = {
      partitions = 3;
      config."retention.ms" = 604800000;
    };
    acls = {
      orders = {
        resource = {type = "TOPIC"; name = "orders";};
        operations = ["WRITE" "READ" "DESCRIBE"];
      };
      workers = {
        resource = {type = "GROUP"; name = "orders-"; patternType = "PREFIXED";};
        operations = ["READ"];
      };
    };
  };
  # The program's Kafka address.
  systemd.service.environment.KAFKA_BOOTSTRAP = config.idr.kafkaClients.${kafkaId}.bootstrapServers;
};
```

```nix
# nix/role/kafka/nixos-module.nix, in the kafka service
imports = [
  top.inputs.idr.modules.service.kafka
  top.self.nixosConfigurations.orders-a.config.system.services."orders-${top.self.idr.meta.roles.orders.id}".idr.kafkaClients.${meta.kafkaId}.module
];
```

The Kafka service can also declare topics and bindings itself, as
`idr.kafka.topics`, and `idr.kafka.acls` with a `principal`. The brokers
apply the declarations:

- They create each declared topic, add the partitions that it lacks, and
  keep its configuration as declared. While a topic's partitions move,
  they add none and leave the reassignment's throttle in place.
- A topic that is no longer declared stays as it is.
- Kafka keeps the replication factor of an existing topic. To change it, an
  operator reassigns the partitions.
- The ACL bindings are exactly those declared. The brokers remove any others.
- One broker at a time applies the declarations, while it holds the mesh
  lease `kafka-access`.
- It applies only the newest declaration, the
  [mesh declaration](../mesh/README.md#declarations) `kafka-access`.

The `access` metrics carry the cluster ID as `kafka_cluster`. The alerts
check the latest successful application across the brokers of that cluster
and report topics that could not be changed.

The principal of a connection is `User:<mesh ID>` of the service that it
comes from. The mesh proves that ID: WireGuard and the firewall admit a
peer only from its own addresses, so no client needs a password or
certificate. A client service of the mesh that no binding names connects
but reaches no topic or group. A connection from a service of a linked
cluster has the principal `User:ANONYMOUS`. The brokers themselves, and a
shell in their workload, are super users. `settings."super.users"` adds
others.

Kafka clients bootstrap at the shared mesh name and then talk to each
broker at its own advertised IPv6 address. WireGuard authenticates and
encrypts the connections. The controller listener is open only to the brokers.

### Monitoring and a local instance

The JMX Exporter serves Kafka's broker, replication and controller metrics on
the workload's loopback. The machine's
[telemetry collector](../telemetry/README.md) reads them. With replicas,
the cluster alerts cover a missing or conflicting KRaft leader, offline
partitions and under-replication. For consumer group lag and alerts, run [KMinion](../kminion/README.md). Kafka logs to the journal.

Omit `replicas` for a single broker and controller with replication factor
and minimum in-sync replicas of one. Without `idr.dataDirs.default.path`, it keeps its
data locally and loses it on an impermanent root after reboot.

Outside the mesh, put the broker and trusted applications in one private
[network namespace](../network/README.md). Every process there has full
access over IPv6 loopback. The broker applies its declared topics locally.
Per-service ACLs and `idr.kafkaClients` need mesh identities.

```nix
# In the orders role, in place of its service above. Here config is the machine's.
idr.network.namespaces."events-${meta.id}" = {};
system.services = {
  "kafka-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.kafka];
    idr.network.join = "events-${meta.id}";
    idr.dataDirs.default.path = "/persist/kafka-${meta.id}";
    idr.kafka = {
      clusterId = "kQMBc5tiRbisTBRjHmF4FQ";
      topics.orders.partitions = 1;
    };
  };
  "orders-${meta.id}" = {
    # ... the application's process
    idr.network.join = "events-${meta.id}";
    systemd.service.environment.KAFKA_BOOTSTRAP =
      config.system.services."kafka-${meta.id}".idr.kafka.bootstrapServers;
  };
};
```
