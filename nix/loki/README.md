## Loki

Run [Grafana Loki](https://grafana.com/oss/loki/) as a workload on the
[IDR service mesh](../mesh/README.md). Loki stores the logs that the
machines' [collectors](../alloy/README.md) send, and
[Grafana](../grafana/README.md) queries them.

Import `modules.service.loki` into a modular service. Write Loki's own
configuration under `idr.loki.settings`, as the
[default package's configuration reference (3.7.10)](https://github.com/grafana/loki/blob/v3.7.10/docs/sources/shared/configuration.md)
describes. Loki serves its HTTP API on port 3100 of its network namespace. No
peer reaches it unless its entry lists the port in `inbound`.

### Three replicas with S3

Enable the same `logs` role on three machines. The replicas share the TSDB
index, the chunks and the rules in S3. Declare the user, the key and the
buckets in the Ceph storage role, with the URL of its
[RADOS gateway](../ceph/README.md#rados-gateways).

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster.rgw = {
  endpoint = "http://${top.self.idr.meta.roles.gateway.s3Id}.mesh";
  users.loki.keys.AKIAEXAMPLE000000001 = {sopsFile = ./loki-s3.enc.json; key = "secret"; generate.password.length = 40; rotate = null;};
  buckets = {
    loki-logs.owner = "loki";
    loki-rules.owner = "loki";
  };
};
```

In the RADOS gateway role, allow Loki to reach the S3 port. The logs role
declares the mesh IDs of Loki and of its sub-service `gateway` in its
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/logs/flake-module.nix
idr.meta.roles.logs.lokiId = "10c100000001";
idr.meta.roles.logs.lokiGatewayId = "10c100000011";
```

```nix
# nix/role/gateway/nixos-module.nix, in the s3 service, written as {config, ...}: { ... }
idr.mesh.peers.${top.self.idr.meta.roles.logs.lokiId} = {
  psk = {sopsFile = ./loki-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  inbound.rgw = {proto = "tcp"; inherit (config.idr.ceph-rgw) port;};
};
```

The logs role takes the S3 key and the RADOS gateway's PSK from those
declarations. The SOPS files include the replicas among their recipients.
Each collector declares a sink named `logs` with the mesh ID of Loki's
gateway.

```nix
# nix/role/logs/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.logs;
  cfg = config.idr.roles.${meta.name};
  roles = top.self.idr.meta.roles;
  accessKey = "AKIAEXAMPLE000000001";
  ceph = top.self.nixosConfigurations.storage-a.config.system.services."ceph-${roles.storage.id}".idr.ceph;
  rgw = top.self.nixosConfigurations.gateway-a.config.system.services."s3-${roles.gateway.id}".idr;
  s3 = {
    endpoint = "${roles.gateway.s3Id}.mesh:${toString rgw.ceph-rgw.port}";
    region = "us-east-1";
    insecure = true;
    s3forcepathstyle = true;
    access_key_id = accessKey;
    secret_access_key = ceph.cluster.rgw.users.loki.keys.${accessKey};
  };
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the log store role";

  config = lib.mkIf cfg.enable {
    system.services."loki-${meta.id}" = {
      imports =
        [top.inputs.idr.modules.service.loki]
        ++ top.idr-lib.alloy.sinkModules {service = "alloy-${roles.monitoring.id}"; sink = "logs"; id = meta.lokiGatewayId;} top.self.nixosConfigurations;
      idr.mesh.id = meta.lokiId;
      idr.mesh.peers.${roles.gateway.s3Id}.psk = rgw.mesh.peers.${meta.lokiId}.psk;
      idr.dataDirs.default = {
        path = "/p1/loki-${meta.id}";
        requiredMount = true;
      };
      idr.loki = {
        gateway.id = meta.lokiGatewayId;
        replicas = {
          enable = true;
          psk = {sopsFile = ./replicas.enc.json; key = "psk"; generate.wireguard.psk = true;};
        };
        settings = {
          schema_config.configs = [{
            from = "2026-12-01";
            store = "tsdb";
            object_store = "s3";
            schema = "v13";
            index = {prefix = "index_"; period = "24h";};
          }];
          storage_config.aws = s3 // {bucketnames = "loki-logs";};
          ruler = {
            enable_api = true;
            storage = {
              type = "s3";
              s3 = s3 // {bucketnames = "loki-rules";};
            };
          };
          limits_config.retention_period = "744h";
        };
      };
    };

    disko.devices.zpool.p1.datasets."loki-${meta.id}".type = "zfs_fs";
  };
}
```

Set the first schema period's `from` date before the first logs. To change
the schema or the store from a later date, add a period. Manage the rules in
the bucket through Loki's rule API. The ruler reads rules from one backend:
set `idr.loki.rules = lib.mkForce {}` if sources contribute
deployment-managed LogQL alerts, as IDR's own modules do, or leave out
`ruler` and its bucket.

For a local evaluation, enable the role on one machine. Omit `replicas`, and
the S3 peer and settings, and use `object_store = "filesystem"` in the schema
period. Loki then stores the chunks and the index in its state directory.

Import the sink module of every machine that runs the collector. Each sink
module opens the gateway's port to its collector. It also adds what only its
machine declares: the labels that Loki keeps as stream labels of OTLP logs,
and the buffer of its collector. A machine that you leave out still sends its
logs, but:

- Loki keeps the labels that only this machine declares on OTLP logs as
  structured metadata, not as stream labels.
- After an outage, Loki can refuse this machine's oldest lines.

The build of Loki's machine evaluates every machine passed to `sinkModules`.

The collectors reach only Loki's gateway, the sub-service `gateway` on each
replica's machine:

- The gateway takes only pushes.
- It listens on one port for each tenant and accepts writes to that port's tenant.
- The sinks of one tenant use one port. One tenant can keep the default port
  3100. Each other tenant needs a port of its own, set in its sinks' `port`.

Without `gateway.id`, the sinks name Loki itself. Loki's port then serves its
whole API, without authentication, to every machine that runs the collector.

IDR binds the dataset's `/p1/loki-<role-id>/data` to each replica's state
directory, for its write-ahead log, active index and caches. Without
`idr.dataDirs.default.path`, the default machine loses that state at boot, as
[Service data directories](../systemd/README.md#data-directories-of-modular-services)
explains. By default Loki refuses logs while the file system of its
write-ahead log is at least 90% full.

If one replica stops sending heartbeats, the other two remove it from
Loki's ingester ring after the heartbeat timeout. It can rejoin with its
original state. To manage removal manually on Loki's `/ring` page, set
`idr.loki.settings.ingester.autoforget_unhealthy = false`.

### Share cached chunks and query results

To reduce repeated reads from S3, give the replicas two
[Memcached](../memcached/README.md) services. Separate memory budgets
keep large chunks from evicting query results. This example uses
[Loki's recommended item sizes](https://github.com/grafana/loki/blob/v3.7.10/docs/sources/operations/caching.md#steps).

```nix
# nix/role/cache/flake-module.nix
idr.meta.roles.cache.lokiChunksId = "10c100000021";
idr.meta.roles.cache.lokiResultsId = "10c100000022";
```

```nix
# nix/role/cache/nixos-module.nix, in its let
lokiCache = id: key: memoryMiB: itemSize: {
  imports = [top.inputs.idr.modules.service.memcached];
  idr.mesh.id = id;
  idr.memcached = {
    inherit memoryMiB;
    extraArgs = ["-I" itemSize];
    clients.${key} = {
      meshId = top.self.idr.meta.roles.logs.lokiId;
      psk = {sopsFile = ./loki-cache.enc.json; inherit key; generate.wireguard.psk = true;};
    };
  };
};

# In config = lib.mkIf cfg.enable { ... }, enabled on cache-a
system.services."loki-chunks-${meta.id}" = lokiCache meta.lokiChunksId "chunks" 4096 "2m";
system.services."loki-results-${meta.id}" = lokiCache meta.lokiResultsId "results" 1024 "5m";
```

Add the client modules and settings to the logs role on every replica.
With `dns+`, Loki refreshes each cache's server list from mesh DNS.
The TSDB index needs no Memcached service.

```nix
# In the loki service, written as {config, ...}: { ... }
imports = let
  caches = top.self.nixosConfigurations.cache-a.config.system.services;
in [
  caches."loki-chunks-${roles.cache.id}".idr.memcached.clients.chunks.module
  caches."loki-results-${roles.cache.id}".idr.memcached.clients.results.module
];
idr.loki.settings = {
  chunk_store_config.chunk_cache_config.memcached_client.addresses = "dns+${config.idr.memcached-client.chunks.address}";
  query_range = {
    cache_results = true;
    results_cache.cache.memcached_client.addresses = "dns+${config.idr.memcached-client.results.address}";
  };
};
```

### A single instance outside the mesh

Use a [private namespace](../network/README.md#place-a-service) for Loki
and its trusted clients. Omit `idr.mesh.id`, or keep the ID and set
`idr.mesh.enable = false`.

```nix
# In the logs role on a machine with /persist, in place of the loki service above
idr.network.namespaces."logs-${meta.id}" = {};
system.services."loki-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.loki];
  idr.network.join = "logs-${meta.id}";
  idr.dataDirs.default = {path = "/persist/loki-${meta.id}"; requiredMount = "/persist";};
  idr.loki.settings.schema_config.configs = [{
    from = "2026-12-01";
    store = "tsdb";
    object_store = "filesystem";
    schema = "v13";
    index = {prefix = "index_"; period = "24h";};
  }];
};
```

Services with `idr.network.join = "logs-<role-id>"` can use the whole API at
`http://127.0.0.1:3100`, including every tenant's logs. Send the tenant
in the `X-Scope-OrgID` header. Give
[Alloy](../alloy/README.md#a-collector-outside-the-mesh) a link from
its own namespace. For alerts, set
`idr.loki.settings.ruler.alertmanager_url` to a reachable Alertmanager.

### Settings

idr sets `server.http_listen_port` from `idr.loki.port`, and Loki listens on
every address of its namespace. idr also runs Loki's internal server on
`127.0.0.1:3101` for the machine's collector. The settings cannot set these,
nor `server.http_listen_address`. These defaults apply, and the settings
replace them:

| Setting | Default |
|---|---|
| `common.path_prefix` | `<state>`, the state directory, `/var/lib/loki-loki-<role-id>` for the service above |
| `storage_config.filesystem.directory` | `<state>/chunks` |
| `common.instance_addr`, `common.replication_factor`, `common.ring.kvstore.store`, `server.grpc_listen_address`, `ingester.lifecycler.min_ready_duration` | `127.0.0.1`, `1`, `inmemory`, `127.0.0.1`, `0s` for a single instance |
| `ruler.storage` | `local`, in the directory of `idr.loki.rules` that the deployment gives |
| `ruler.poll_interval` | `1m` |
| `ruler.wal.dir` | `<state>/ruler-wal` |
| `compactor.retention_enabled` | `true` |
| `compactor.delete_request_store` | the `object_store` of the last schema period |
| `limits_config.deletion_mode` | `disabled` |
| `limits_config.otlp_config.resource_attributes.ignore_defaults` | `true`: only the entries of `attributes_config` make resource attributes of OTLP logs stream labels |
| `limits_config.reject_old_samples_max_age` | the largest buffer of the collectors and 30 minutes, when that is longer than Loki's default week |
| `analytics.reporting_enabled` | `false` |

Entries of `schema_config.configs` merge by `from`, and Loki gets them sorted
by it. A `null` setting is left out.

idr adds an entry to
`limits_config.otlp_config.resource_attributes.attributes_config`. It makes
`machine`, `source`, `service.name` and the labels of the collectors stream
labels. An extra stream label is an entry of its own. `lib.mkForce` replaces
the whole list. A replaced list still needs `machine`, `source` and
`service.name`, because logs are found by them.

### Tenants

Loki keeps the logs of each tenant apart. A collector's sink names the tenant
that it writes to, and a Grafana data source names the one that it reads.
Both are `anonymous` by default. Loki trusts the name that a client gives. For
a collector, that is the tenant of the gateway's port.

`limits_config` holds the limits of each tenant. With one tenant for all
machines, these are the limits of the whole fleet. Loki reads per-tenant
limits from a runtime file every 10 seconds, so a change needs no restart:

```nix
# nix/role/logs/nixos-module.nix, in the loki service, written as {config, ...}: { ... }
configData."runtime.json".text = builtins.toJSON {
  overrides.security.retention_period = "8760h";
};
idr.loki.settings.runtime_config.file = config.configData."runtime.json".path;
```

Loki keeps the previous limits when it cannot read a changed file. It does not
start with such a file.

### Rules and alerts

Loki's ruler evaluates the rule groups of `idr.loki.rules` on the logs of
their tenant. To use these rules, which the deployment manages, keep the
default local ruler store with the same rule files on every replica. The
LogQL alert groups that sources declare in `idr.telemetry` arrive in the
tenant of each sink that takes the source's logs, as
[Alerts](../telemetry/README.md#alerts) describes. A role can add rules of its
own.

```nix
# nix/role/logs/nixos-module.nix, in the loki service
idr.loki.alertmanager = {
  id = top.self.idr.meta.roles.alerting.alertmanagerId;
  psk = {sopsFile = ./alerting-psk.enc.json; key = "loki"; generate.wireguard.psk = true;};
};
idr.loki.rules.anonymous.operations.ssh.rules = [{
  alert = "SshUnknownUsers";
  expr = ''sum by (machine) (count_over_time({source="ssh"} |= "Invalid user" [10m])) > 50'';
  labels.severity = "page";
}];
```

The [Alertmanager](../alertmanager/README.md)'s service imports
`top.self.nixosConfigurations.logs-1.config.system.services."loki-${top.self.idr.meta.roles.logs.id}".idr.loki.alertmanager.module`,
which lets Loki in. Loki finds every ready instance at the mesh name and sends
alerts to each one with `dns+http://<id>.mesh:<port>`. IDR's Loki package
enables DNS address discovery for these URLs.

### Retention

`limits_config.retention_period` is how long Loki keeps logs, by default
forever. Every 10 minutes the compactor marks older logs, and it deletes them
2 hours later. A tenant's own period goes in the runtime file.

Loki's deletion API stays off, because every peer of the port could use it.
With `limits_config.deletion_mode = "filter-and-delete"`, globally or for a
tenant in the runtime file, Loki deletes the logs that a request selects, a
day after the request.

With replicas, each replica keeps a request for itself and only the one
that compacts carries it out. Send requests with `idr-loki`, which gives
them to every replica that the machine knows. It does not know one that has
been down since the machine started: run the command again once that
replica is back. Install it on a machine of the service:

```nix
# nix/role/logs/nixos-module.nix, in the role's config = lib.mkIf cfg.enable { ... }
# The role module takes pkgs as an argument.
environment.systemPackages = [top.inputs.idr.packages.${pkgs.stdenv.hostPlatform.system}.idr-loki];
```

```console
# idr-loki loki-<role-id> delete '{source="ssh"} |= "token"' --tenant anonymous --start 2026-12-27T10:00:00Z --end 2026-12-27T11:00:00Z
# idr-loki loki-<role-id> deletions --tenant anonymous
```

Here `loki-<role-id>` is the service's name. Without tenants
(`auth_enabled = false`), give `--tenant fake`. `delete` fails and names a
replica that did not confirm the request, and prints the command to send it
again: a replica that already has the request gets no second one. It prints
the command that cancels the request, which each replica allows for 24 hours.
`deletions` shows the request's state on each replica. `processed` on one of
them means done, and the others stay `received`. Queries hide the lines
within about 5 minutes. Loki writes the selector to each replica's journal,
so select by labels and time where you can, not by the secret.

### Secrets

To rotate the example's S3 credential:

1. Deploy a second Ceph key.
2. Deploy Loki with the new access key.
3. Remove the old key after all replicas use the new one.

For an external object store, give the [egress](../envoy/README.md#gateways)
the endpoint in `egress.hosts`, a [route](../network/README.md#route-traffic)
to its port and a [DNS upstream](../network/README.md#resolve-names).

### Deployments

Loki cannot reload its settings. A change of its settings, its package or a
secret restarts it. A label that a collector adds also restarts it. A start
waits until Loki replayed its write-ahead log and answers `/ready`, and so
does a deployment that restarts Loki.

During a rolling restart, each replica flushes its chunks to S3 when it stops,
while the others serve writes and queries. Collectors keep what they cannot
send during an outage. The runtime file and the rule files change without a
restart.

### Monitoring

`systemctl status loki-<role-id>.service` and its journal show the
instance's state.
The machine's collector reads Loki's metrics and profiles on the internal
server, which serves neither pushes nor queries. Route them as those of any
[source](../telemetry/README.md). The source has the service's name. The
service declares the [dashboard](../telemetry/README.md#dashboards) `loki`, in
the folder "Loki". It shows Loki's metrics, its journal and its gateway's
metrics.

Send Loki's metrics to [Mimir](../mimir/README.md#rules-and-alerts) to
monitor Loki itself, including its evaluation of LogQL alerts. The
following [defaults](../telemetry/README.md#alerts) are in `idr-loki`.
The wait starts when the condition holds over the rolling window.

| Alert | Condition on one instance | Window | Wait |
|---|---|---|---|
| `IdrLokiEntriesRejected` | At least 100 rejected entries for one reason | 10 min | 15 min |
| `IdrLokiFlushesFailing` | A failure writing chunks to storage | 15 min | 20 min |
| `IdrLokiRequestsFailing` | At least five HTTP 5xx responses and over 5% of responses on a route, excluding 4xx | 10 min | 15 min |
| `IdrLokiPushesSlow` | Over 10% of pushes take longer than five seconds | 15 min | 15 min |
| `IdrLokiQueriesSlow` | Over half of reads take longer than five seconds | 15 min | 15 min |
| `IdrLokiRuleEvaluationsFailing` | A rule evaluation fails | 15 min | 20 min |
| `IdrLokiRuleEvaluationsMissed` | A rule group misses an evaluation | 15 min | 20 min |
| `IdrLokiNotificationsDropped` | Loki drops a notification to an Alertmanager | 15 min | None |
| `IdrLokiWalCorrupted` | Loki finds corruption replaying the write-ahead log | 1 hour | None |

The latency rules need at least 20 requests on the route. Probes and
long-lived tail requests stay out of the HTTP alerts.

`IdrLokiWalDiskFull` fires while Loki throttles writes or when it reports
a disk-full event in the last 15 minutes. A custom
`ingester.wal.disk_full_threshold` of `0.8`, for example, puts this rule
in `idr-loki-wal-0_8`. Zero disables throttling.

With the default ten-minute compaction schedule, `IdrLokiCompactionStalled`
fires if the latest success stays over 30 minutes old for 90 minutes.
Single instances use `idr-loki-compaction`. With `replicas.enable`, send
all replicas' metrics to the same Mimir tenant. The group
`idr-loki-compaction-<mesh ID>` follows the latest success across the
cluster, including a change of leader. For a manually assembled cluster
or a different schedule, supply a rule for its membership and interval.

Leave `idr_loki_compactor`, `idr_loki_wal_limit`, `le` and the
`exported_*` names available when choosing telemetry labels.
