## KMinion

[KMinion](https://github.com/redpanda-data/kminion) measures how far a
[Kafka](../kafka/README.md) consumer group trails the end of a topic.
Run one instance per cluster on a machine with a
[telemetry collector](../telemetry/README.md).

### Monitor a group on the mesh

The `lag` service on `monitor1` watches a group named `orders-worker` on
the [orders topic](../kafka/README.md#clients-topics-and-acls). It reads
committed offsets through Kafka's Admin API without reading messages.
Keep the peer key in its own SOPS file.

```nix
# In the monitoring role
system.services.lag = {
  imports = [top.inputs.idr.modules.service.kminion];
  idr.mesh.id = "4b61666b6104";
  idr.kafkaClients."4b61666b6101" = {
    psk = {sopsFile = ./lag-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
    acls = {
      orders = {
        resource = {type = "TOPIC"; name = "orders";};
        operations = ["DESCRIBE" "DESCRIBE_CONFIGS"];
      };
      workers = {
        resource = {type = "GROUP"; name = "orders-worker";};
        operations = ["DESCRIBE"];
      };
    };
  };
  idr.telemetry.alerts.orders.rules.OrdersBehind = {
    expr = ''kminion_kafka_consumer_group_topic_lag{source="lag",endpoint="kminion",group_id="orders-worker",topic_name="orders"} > 1000'';
    for = "10m";
    annotations.summary = "The orders workers have more than 1000 messages pending.";
  };
};

# In the broker role, alongside the other client imports
system.services.kafka.imports = [
  top.self.nixosConfigurations.monitor1.config.system.services.lag.idr.kafkaClients."4b61666b6101".module
];
```

Deploy both roles together. KMinion gets the bootstrap address from the
Kafka client declaration and retries the initial connection while brokers
start. A group needs to commit offsets before its lag appears. Choose
the [alert](../telemetry/README.md#alerts) threshold and duration for the
consumer's usual throughput. The default alerts cover the exporter itself.

The collector scrapes `127.0.0.1:8080/metrics` in the service's namespace.
By default KMinion sums lag across partitions for each group and topic.
For partition detail, set
`idr.kminion.settings.minion.consumerGroups.granularity` to `"partition"`.
Use [KMinion's YAML settings](https://github.com/redpanda-data/kminion/blob/v2.2.13/docs/reference-config.yaml)
as Nix attributes and `idr.kminion.package` for a compatible build. A change
to the settings or their secrets restarts the exporter. Use Kafka ACLs to
restrict access. KMinion's filters can narrow the exported series after
it queries Kafka.

### Other broker addresses

With the [standalone Kafka example](../kafka/README.md#monitoring-and-a-local-instance),
give KMinion the broker address and join the same private namespace.

```nix
# In the role with the local broker
system.services.lag = {
  imports = [top.inputs.idr.modules.service.kminion];
  idr.network.join = "events";
  idr.kminion.settings = {
    kafka.brokers = [config.system.services.kafka.idr.kafka.bootstrapServers];
    minion.consumerGroups.allowedGroups = ["/^orders-/"];
  };
};
```

For an external cluster, allow the bootstrap and advertised broker addresses
through an [egress gateway](../envoy/README.md#gateways). For example, with
SASL over TLS, use a [runtime secret](../secrets/README.md#secrets-in-module-options)
for the password.

```nix
# In the role with the egress grant
system.services.lag.idr.kminion.settings.kafka = {
  brokers = ["broker.example.com:9093"];
  tls.enabled = true;
  sasl = {
    enabled = true;
    mechanism = "SCRAM-SHA-512";
    username = "lag";
    password = {sopsFile = ./lag.enc.json; key = "password";};
  };
};
```

For client certificates or Kerberos, use a secret at `kafka.tls.keyFilepath`
or `kafka.sasl.gssapi.keyTabPath`.
To rotate a login, grant its replacement the same access, deploy KMinion
with the new credentials and check that lag is being collected before
retiring the old login.
