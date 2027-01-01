## Tempo

Run [Grafana Tempo](https://grafana.com/oss/tempo/) on the
[IDR service mesh](../mesh/README.md) or in a private namespace.
Tempo stores traces from the machines' [collectors](../alloy/README.md), and
[Grafana](../grafana/README.md) queries them.

Import `modules.service.tempo` into a modular service. Write Tempo's own
configuration under `idr.tempo.settings`, as the
[default package's configuration reference (3.1.1)](https://github.com/grafana/tempo/blob/v3.1.1/docs/sources/tempo/configuration/_index.md)
describes. Tempo receives traces with OTLP over gRPC on port 4317 of its
namespace, and answers queries on port 3200. No mesh peer reaches either port
unless its entry lists the port in `inbound`.

### Three replicas with Kafka and S3

Enable the same `traces` role on three machines:

- Each replica runs Tempo's distributor, live-store, querier, query-frontend
  and backend worker, each as a unit of its mesh workload.
- The block-builder and the backend scheduler run once, on one of the
  machines at a time. They run as the sub-service `backend`, with a mesh ID
  of its own.
- The distributors write the spans to a Kafka topic. Every live-store reads
  all of them, for recent queries.
- The block-builder writes the spans as blocks to S3, which every replica
  reads.

Declare the S3 user, key and bucket in the Ceph storage role, with the URL of
its [RADOS gateway](../ceph/README.md#rados-gateways).

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster.rgw = {
  endpoint = "http://${top.self.idr.meta.roles.gateway.s3Id}.mesh";
  users.tempo.keys.AKIAEXAMPLE000000002 = {sopsFile = ./tempo-s3.enc.json; key = "secret"; generate.password.length = 40; rotate = null;};
  buckets.tempo-traces.owner = "tempo";
};
```

The replicas and the backend share Tempo's S3 settings, including the
client's secret key. Give the backend its own mesh peer on the gateway. The
traces role declares the mesh IDs of Tempo and of its sub-services `backend`
and `gateway` in its [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/traces/flake-module.nix
idr.meta.roles.traces.tempoId = "7e3900000001";
idr.meta.roles.traces.tempoBackendId = "7e3900000002";
idr.meta.roles.traces.tempoGatewayId = "7e3900000011";
```

```nix
# nix/role/gateway/nixos-module.nix, in the s3 service, written as {config, ...}: { ... }
idr.ceph-rgw.clients.tempo = {
  meshId = top.self.idr.meta.roles.traces.tempoId;
  psk = {sopsFile = ./tempo-psk.enc.json; key = "replicas"; generate.wireguard.psk = true;};
  user = "tempo";
  accessKey = "AKIAEXAMPLE000000002";
  bucket = "tempo-traces";
};
idr.mesh.peers.${top.self.idr.meta.roles.traces.tempoBackendId} = {
  psk = {sopsFile = ./tempo-psk.enc.json; key = "backend"; generate.wireguard.psk = true;};
  inbound.rgw = {proto = "tcp"; inherit (config.idr.ceph-rgw) port;};
};
```

The [Kafka brokers](../kafka/README.md) import the module that the traces role
declares for them. It grants the replicas and the backend what each needs.

```nix
# nix/role/kafka/nixos-module.nix, in the kafka service
imports = [top.self.nixosConfigurations.traces-a.config.system.services."tempo-${top.self.idr.meta.roles.traces.id}".idr.tempo.replicas.kafka.module];
```

The traces role imports the S3 client and the backend's mesh peer.
It declares the brokers in `replicas.kafka`, which also sets
`ingest.kafka.address`. The SOPS files include the replicas among their
recipients, and the file of the Kafka PSK also the brokers. Each collector
declares a sink named `traces` with the mesh ID of Tempo's gateway. Grafana
declares the data source `traces`.

```nix
# nix/role/traces/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.traces;
  cfg = config.idr.roles.${meta.name};
  roles = top.self.idr.meta.roles;
  s3 = top.self.nixosConfigurations.gateway-a.config.system.services."s3-${roles.gateway.id}".idr;
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the trace store role";

  config = lib.mkIf cfg.enable {
    system.services."tempo-${meta.id}" = {config, ...}: let
      storage = config.idr.ceph-rgw-client.tempo;
    in {
      imports =
        [
          top.inputs.idr.modules.service.tempo
          s3.ceph-rgw.clients.tempo.module
          top.self.nixosConfigurations.grafana-1.config.system.services."grafana-${roles.grafana.id}".idr.grafana.datasources.traces.module
        ]
        ++ top.idr-lib.alloy.sinkModules {service = "alloy-${roles.monitoring.id}"; sink = "traces"; id = meta.tempoGatewayId;} top.self.nixosConfigurations;
      idr.mesh.id = meta.tempoId;
      services.backend.imports = [s3.mesh.peers.${meta.tempoBackendId}.module];
      idr.tempo = {
        gateway.id = meta.tempoGatewayId;
        replicas = {
          enable = true;
          psk = {sopsFile = ./replicas.enc.json; key = "psk"; generate.wireguard.psk = true;};
          backendId = meta.tempoBackendId;
          kafka = {
            id = roles.kafka.kafkaId;
            psk = {sopsFile = ./kafka-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
          };
        };
        settings = {
          storage.trace = {
            backend = "s3";
            s3 = {
              endpoint = storage.address;
              inherit (storage) bucket;
              region = "us-east-1";
              insecure = !storage.tls;
              forcepathstyle = true;
              access_key = storage.accessKey;
              secret_key = storage.secretKey;
            };
          };
          backend_worker.compaction.block_retention = "168h";
        };
      };
    };
  };
}
```

The brokers create the topic, `tempo-<mesh ID>` by default:

- The topic has one partition, which Kafka keeps three times.
- All spans pass through this partition and the one block-builder. So the
  replicas add availability and query capacity, not ingest capacity.
- Tempo takes spans while two of the three brokers run.
- The topic keeps the spans for the brokers' `log.retention.hours`, 7 days by
  default, on every broker. Size the brokers' disks for it, or give the topic
  a shorter retention of its own in the Tempo service's
  `idr.kafkaClients.<brokers' ID>.topics.<topic>.config."retention.ms"`.
- Keep that retention longer than the backend may stay down. Otherwise the
  spans that the backend did not write yet are lost.

With the default package, a replica waits for access to its Kafka consumer
group before becoming ready. When the brokers grant access, its live-store
starts reading without a restart.

While one machine is down, the other replicas take and answer traces. The
backend moves to another machine within the
[singleton's lease](../mesh/README.md#a-single-active-instance). The new
block-builder resumes from the last committed Kafka offset. The
live-store of each replica keeps the last 20 minutes of all spans on its disk.
It keeps nothing that Kafka and S3 do not hold: at boot, it reads the last 40
minutes of spans from Kafka.

Tempo keeps traces for `backend_worker.compaction.block_retention`, 14 days by
default.

Import the sink module of every machine that runs the collector. Each sink
module opens port 4317 of the gateway to its collector, and gives Tempo the
buffer of that collector. The collectors reach only the gateway, the
sub-service `gateway` on each replica's machine:

- The gateway takes only spans.
- It listens on one port for each tenant and accepts writes to that port's tenant.
- The sinks of one tenant use one port. One tenant can keep the default port
  4317. Each other tenant needs a port of its own, set in its sinks' `port`.

The data source's module opens the tenant's port on the
[query gateway](../grafana/README.md#data-sources) to Grafana. Ordinarily
the first tenant uses port 3200.

### Cache block lookups

To reduce S3 reads during searches and trace ID lookups, cache Parquet
footers and Bloom filters in [Memcached](../memcached/README.md). This
example runs a cache on each replica's machine. The replicas and the
backend share the cache settings and need separate mesh grants.

```nix
# nix/role/traces/flake-module.nix
idr.meta.roles.traces.traceCacheId = "7e3900000021";
```

```nix
# In the traces role
config = lib.mkIf cfg.enable (lib.mkMerge [
  {
    # ... the existing traces role configuration
  }
  {
    system.services."trace-cache-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.memcached];
      idr.mesh.id = meta.traceCacheId;
      idr.memcached = {
        memoryMiB = 512;
        clients.tempo = {
          meshId = meta.tempoId;
          psk = {sopsFile = ./cache.enc.json; key = "tempo"; generate.wireguard.psk = true;};
        };
        clients.backend = {
          meshId = meta.tempoBackendId;
          psk = {sopsFile = ./cache.enc.json; key = "backend"; generate.wireguard.psk = true;};
        };
      };
    };
    system.services."tempo-${meta.id}" = let
      clients = config.system.services."trace-cache-${meta.id}".idr.memcached.clients;
    in {config, ...}: {
      imports = [clients.tempo.module];
      services.backend.imports = [clients.backend.module];
      idr.tempo.settings.cache.caches = [{
        roles = ["bloom" "parquet-footer"];
        memcached.addresses = "dns+${config.idr.memcached-client.tempo.address}";
      }];
    };
  }
]);
```

With `dns+`, Tempo refreshes the list of ready cache instances every
minute and distributes keys among them. Check hits and misses by role
in `tempodb_cache_requests_total`.

### A single instance

For a local evaluation, enable the role on one machine. Omit `replicas`, the
Kafka client, the S3 peer and settings, and the optional cache. Tempo then
runs as one process and keeps its blocks in its state directory. Set
[`idr.dataDirs.default.path`](../systemd/README.md#data-directories-of-modular-services).
Without it, the default machine loses the traces at every boot. Instances that
shared the service ID would each keep only the traces that reached them.

Outside the mesh, give Tempo a private
[network namespace](../network/README.md#place-a-service). Omit `idr.mesh.id`
or keep the ID and set `idr.mesh.enable = false`.

```nix
# In the traces role, in place of the tempo service above
{
  idr.network.namespaces."traces-${meta.id}" = {};
  system.services."tempo-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.tempo];
    idr.network.join = "traces-${meta.id}";
    idr.dataDirs.default.path = "/persist/tempo-${meta.id}";
  };
}
```

Trusted clients in `traces-<role-id>` can send spans to `127.0.0.1:4317` and
query `http://127.0.0.1:3200`. Supply the tenant in `X-Scope-OrgID`.
Tempo accepts any tenant from a client that can reach it.

### Settings

idr sets the listeners from `idr.tempo.port` and `idr.tempo.otlpPort`, on
every address of the namespace. It runs Tempo's internal server on
`127.0.0.1:3101` for the machine's collector. These defaults apply, and the
settings replace them:

| Setting | Default |
|---|---|
| `storage.trace.backend` | `local`, in `<state>/blocks` |
| `storage.trace.wal.path`, `live_store.wal.path`, `live_store.shutdown_marker_dir`, `backend_scheduler.local_work_path` | below the state directory |
| `live_store.wal.ingestion_time_range_slack`, and `block_builder.wal.ingestion_time_range_slack` with replicas | the largest `buffer` of the sinks that send to Tempo, and 30 minutes |
| `multitenancy_enabled`, `stream_over_http_enabled` | `true` |
| `server.grpc_listen_address` | `127.0.0.1`, without replicas |
| `server.register_instrumentation` | `false`: metrics and profiles are on the internal server |
| `overrides.defaults.ingestion.max_traces_per_user` | `0`, no limit |
| `distributor.receivers.otlp.protocols.grpc.max_recv_msg_size_mib` | `16`: a collector drops a larger batch of spans. Keep it below `overrides.defaults.ingestion.burst_size_bytes`. |
| `backend_worker.finish_on_shutdown_timeout` | `5s` |
| `usage_report.reporting_enabled` | `false` |
| `ingest.kafka.topic` | `tempo-<mesh ID>`, with replicas |
| `ingest.kafka.auto_create_topic_default_partitions` | `0`, with replicas: Tempo leaves the brokers' `num.partitions`, which applies to all their topics, as it is |

With replicas, idr also sets each component's `target`, listeners and
memberlist. It assigns every live-store and the block-builder to the topic's
partition 0.

### Tenants

Tempo keeps the traces of each tenant apart. A collector's sink names the
tenant that it writes to, and a Grafana data source names the one that it
reads. Both are `anonymous` by default. Tempo trusts the name that a client
gives, and refuses a query without one.

`overrides.defaults` holds the limits of each tenant. With one tenant for all
machines, these are the limits of the whole fleet. Spans of a trace larger
than `overrides.defaults.global.max_bytes_per_trace` are dropped after Tempo
acknowledged them. Only `tempo_discarded_spans_total` shows that.

Tempo reads per-tenant limits from a runtime file every 10 seconds, so a
change needs no restart. An entry for a tenant, or for `"*"` (every tenant
without an entry of its own), replaces all of `overrides.defaults`:

- A limit that the entry leaves out is zero.
- A zero `ingestion.rate_limit_bytes` or `burst_size_bytes` refuses every
  push.

```nix
# nix/role/traces/nixos-module.nix, in the tempo service
configData."overrides.json".text = builtins.toJSON {
  overrides."*" = {
    ingestion = {
      rate_limit_bytes = 30000000;
      burst_size_bytes = 30000000;
      max_traces_per_user = 0;
    };
    global.max_bytes_per_trace = 10000000;
  };
};
idr.tempo.settings.overrides.per_tenant_override_config = config.configData."overrides.json".path;
```

Tempo keeps the previous limits when it cannot read a changed file. It does
not start with such a file.

### Late spans

While Tempo is down, the collectors keep traces in a queue on disk and send
them when Tempo is back. Tempo stores spans of any age and finds each one by
its trace ID. A search over a span's own time finds the span only if it
arrived soon enough after that time:

- The limit is the largest `buffer` of the collectors' sinks, plus 30
  minutes. Set `buffer` to the longest outage after which searches should
  find what the collectors kept.
- A span that arrived more than 15 minutes late appears in searches once
  Tempo writes it to a block, within about five minutes.

### Secrets

A [secret reference or source](../secrets/README.md#secrets-in-module-options)
can take the place of any string in the settings, such as the key of an
object store:

```nix
# nix/role/traces/nixos-module.nix, in the tempo service,
# with this storage.trace in place of the one above
imports = [top.inputs.idr.modules.service.envoy-gateways];
idr.envoy.gateways.outbound = {
  id = top.self.idr.meta.roles.egress.egressId;
  psk = {sopsFile = ./egress-psk.enc.json; key = "egress"; generate.wireguard.psk = true;};
  egress.hosts = ["s3.example.com:443"];
};
idr.tempo.settings.storage.trace = {
  backend = "s3";
  s3 = {
    endpoint = "s3.example.com";
    region = "eu-central-1";
    bucket = "traces";
    access_key = "tempo";
    secret_key = {sopsFile = ./tempo.enc.json; key = "s3";};
  };
};
```

Tempo reads the secret, without trailing newlines, when it starts.
Import the Tempo service's `idr.envoy.gateways.outbound.module` on the
[Envoy egress](../envoy/README.md#gateways). Give the gateway a
[route](../network/README.md#route-traffic) to the store on TCP port 443.
With replicas, the backend reads and writes the store too: declare the
gateway in `services.backend` as well, and import that module on the egress.

### Remove traces

Tempo reports a redaction as done once it is planned, and forgets it without
an error when the backend restarts before the end. Use `idr-tempo`, which
submits the redaction, waits and checks that the traces are gone. Install it
on a machine of the service:

```nix
# nix/role/traces/nixos-module.nix, in the role's config = lib.mkIf cfg.enable { ... }
# The role module takes pkgs as an argument.
environment.systemPackages = [top.inputs.idr.packages.${pkgs.stdenv.hostPlatform.system}.idr-tempo];
```

```console
# idr-tempo tempo-<role-id> redact --tenant shop 5b8efff798038103d269b633813fc60c
```

Here `tempo-<role-id>` is the service's name. Give up to 1000 trace IDs, as
arguments or on standard input. Without tenants
(`multitenancy_enabled = false`), give `--tenant single-tenant`. With the
default `storage.trace.blocklist_poll`
the command takes 10 to 15 minutes, or 6 to 10 where the store has none of
the traces, and `--timeout` (`30min` by default) ends its wait. It fails,
and prints the command to run again, in four cases:

- A trace is still among a replica's recent traces. A redaction does not
  reach it there: run the command again about 25 minutes after the trace's
  last span.
- A trace is still in the object store, as after a restart of the backend,
  or when spans of it arrived meanwhile.
- Queries do not find every span that Tempo took before the command, as
  when the block-builder is behind or a restarted querier could not read
  the object store. To see this, the command writes a trace of its own,
  named `idr-tempo redact`, to the tenant, where it stays for the retention.
- A replica could not be asked, or its live-store has not read the command's
  own trace from Kafka: it can still return older spans once it reads them.

Running it again is safe. An ID that the store never had is printed as
`not in the object storage` at the end and counts as removed, so check that
line for a wrong tenant or ID.

### Deployments

Apart from the per-tenant file, Tempo cannot reload its settings. A change of
its settings, its package or a secret restarts it. A collector whose buffer
becomes the largest also restarts it. The start of a single instance waits
until Tempo replayed its write-ahead log and answers `/ready`, and so does a
deployment that restarts it. Meanwhile the collectors keep what they cannot send, and send it once
Tempo is back.

With replicas, a deployment restarts the replicas one at a time, with all
their components. Each replica restarts once the previous one answers again.
A replica that starts before the brokers of `replicas.kafka` or an object
store on the mesh are ready waits for them. Its units are active meanwhile,
and it takes traffic once all its components answer `/ready`.
The backend restarts on the machine that runs it.

### Monitoring

`systemctl status tempo-<role-id>.service` and its journal show the
instance's state.
The machine's collector reads Tempo's metrics and profiles on the internal
server, which serves neither pushes nor queries. Route them as those of any
[source](../telemetry/README.md). The source has the service's name. While
Tempo has no work to compact, it logs `error calling scheduler` with
`no jobs found` about once a minute.

With replicas, each component runs as a unit of its own, such as
`tempo-<role-id>-live-store.service`. The collector reads the metrics and
profiles of each.
`systemctl is-active idr-mesh-active@tempo-<role-id>-backend.target` tells
whether a machine runs the backend, in `tempo-<role-id>-backend.service` and
`tempo-<role-id>-backend-block-builder.service`.

Route Tempo's metrics to [Mimir](../mimir/README.md#rules-and-alerts).
With replicas, include the backend source, here `tempo-<role-id>-backend`. The
[default rules](../telemetry/README.md#alerts) name the machine and
source. A trace that exceeds the size limit can trigger a loss alert
on more than one replica because each reads the same spans.

The group `idr-tempo` watches ingestion, the live-store and queries.
The wait starts when the condition holds over the rolling window.

| Alert | Condition | Window | Wait |
|---|---|---|---|
| `IdrTempoSpansLost` | Tempo discards spans after accepting them | 15 min | None |
| `IdrTempoSpansRefused` | At least 100 spans refused for one reason | 10 min | 15 min |
| `IdrTempoRecordsDropped` | The live-store drops Kafka records, excluding old records it skips on startup | 15 min | None |
| `IdrTempoBlockCompletionsFailing` | The live-store fails to complete a block | 15 min | 20 min |
| `IdrTempoBlockFlushesFailing` | A single instance fails to write a completed block to storage | 15 min | 20 min |
| `IdrTempoQueriesFailing` | At least five HTTP 5xx responses and over 5% of responses on a query route, excluding 4xx | 10 min | 15 min |
| `IdrTempoQueriesSlow` | Over half of at least 20 HTTP queries on a route take longer than ten seconds | 15 min | 15 min |

With Kafka, two alerts watch consumers with unread records. Each fires
after 15 minutes behind. A consumer also counts as behind if it has
unread records and has made no progress in the last five minutes.

- `IdrTempoLiveStoreBehind` checks for lag over five minutes. Processing
  records counts as progress.
- `IdrTempoBlockBuilderBehind` checks for lag over 15 minutes. Writing
  blocks counts as progress. Its group, `idr-tempo-block-builder`, also
  watches for span loss in the block-builder.

The `idr-tempo-scheduler` group follows the scheduler on a single
instance or on the backend. It checks each job type separately.

- `IdrTempoBackendJobsFailing` fires after two hours with a failure in
  every 90-minute window.
- `IdrTempoBackendJobsStalled` fires when the queue stays nonempty for
  an hour and each check finds no completed job in the preceding hour.
- `IdrTempoBackendStateNotSaved` fires after 20 minutes with a failure
  saving the work queue in every 15-minute window.
