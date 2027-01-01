## Mimir

Run [Grafana Mimir](https://grafana.com/oss/mimir/) to store metrics from
[collectors](../alloy/README.md) and serve queries from Grafana.

### Three replicas on object storage

Give all three replicas the same [mesh ID](../mesh/README.md), peer PSK
and storage settings.
Prepare the [Ceph cluster and its RADOS gateway](../ceph/README.md#rados-gateways),
then declare an S3 user and bucket for Mimir. The cluster creates the bucket
through the RADOS gateway.

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster.rgw = {
  endpoint = "http://${top.self.idr.meta.roles.gateway.s3Id}.mesh";
  users.mimir.keys.MIMIRMETRICS000001 = {sopsFile = ./mimir-s3.enc.json; key = "secret"; generate.password.length = 40; rotate = null;};
  buckets.mimir-blocks.owner = "mimir";
};
```

On the RADOS gateway, give Mimir an S3 client. Include every replica's
machine among the recipients of both the S3 key and the mesh PSK. The metrics
role declares the mesh IDs of Mimir and of its sub-service `gateway` in its
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/metrics/flake-module.nix
idr.meta.roles.metrics.mimirId = "cccccccccccc";
idr.meta.roles.metrics.mimirGatewayId = "cccccccccccd";
```

```nix
# nix/role/gateway/nixos-module.nix, in the s3 service
idr.ceph-rgw.clients.mimir = {
  meshId = top.self.idr.meta.roles.metrics.mimirId;
  psk = {sopsFile = ./mimir-peer.enc.json; key = "psk"; generate.wireguard.psk = true;};
  user = "mimir";
  accessKey = "MIMIRMETRICS000001";
  bucket = "mimir-blocks";
};
```

In the metrics role, import the S3 client module. `gateway.id` gives Mimir its
[gateway for the collectors](#settings-and-access).

```nix
# nix/role/metrics/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.metrics;
  cfg = config.idr.roles.${meta.name};
  roles = top.self.idr.meta.roles;
  machines = top.self.nixosConfigurations;
  s3 = machines.gateway-a.config.system.services."s3-${roles.gateway.id}";
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the metrics store role";

  config = lib.mkIf cfg.enable {
    system.services."mimir-${meta.id}" = {config, ...}: let
      storage = config.idr.ceph-rgw-client.mimir;
    in {
      imports =
        [
          top.inputs.idr.modules.service.mimir
          s3.idr.ceph-rgw.clients.mimir.module
        ]
        ++ top.idr-lib.alloy.sinkModules {service = "alloy-${roles.monitoring.id}"; sink = "metrics"; id = meta.mimirGatewayId;} machines;
      idr.dataDirs.default = {
        path = "/p1/mimir-${meta.id}";
        requiredMount = true;
      };
      idr.mimir = {
        gateway.id = meta.mimirGatewayId;
        replicas = {
          enable = true;
          psk = {sopsFile = ./replicas.enc.json; key = "psk"; generate.wireguard.psk = true;};
        };
        settings = {
          common.storage = {
            backend = "s3";
            s3 = {
              endpoint = storage.address;
              insecure = !storage.tls;
              access_key_id = storage.accessKey;
              secret_access_key = storage.secretKey;
            };
          };
          blocks_storage.s3.bucket_name = storage.bucket;
          limits.compactor_blocks_retention_period = "90d";
        };
      };
    };

    disko.devices.zpool.p1.datasets."mimir-${meta.id}".type = "zfs_fs";
  };
}
```

Set `idr.roles.${top.self.idr.meta.roles.metrics.name}.enable = true` on each
of the three machines. Each keeps its write-ahead log and recent blocks in
its own `/p1/mimir-<role-id>/data`.
Without [persistent service state](../systemd/README.md#data-directories-of-modular-services),
a reboot discards that local data. Mimir keeps uploaded blocks until
`limits.compactor_blocks_retention_period` expires them.
Moving an existing filesystem-backed instance to object storage requires
migrating its blocks before switching the backend.

Collectors declare a sink named `metrics` with `kind = "mimir"` and the
mesh ID of Mimir's gateway. `sinkModules` imports the sink module of each
collector. Each sink module grants that collector access, and brings its
buffer and its alert rules. It also makes the Mimir role evaluate that
collector's machine.

### Cache repeated queries

For dashboards that repeatedly query the same time ranges, give all
replicas a shared [Memcached](../memcached/README.md) service.

```nix
# nix/role/cache/flake-module.nix
idr.meta.roles.cache.mimirResultsId = "ca0000000001";

# In the cache role on cache-1
system.services."mimir-results-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.memcached];
  idr.mesh.id = meta.mimirResultsId;
  idr.memcached = {
    memoryMiB = 512;
    clients.mimir = {
      meshId = top.self.idr.meta.roles.metrics.mimirId;
      psk = {sopsFile = ./mimir-cache.enc.json; key = "psk"; generate.wireguard.psk = true;};
    };
  };
};

# In the metrics role, in the mimir service
imports = [machines.cache-1.config.system.services."mimir-results-${roles.cache.id}".idr.memcached.clients.mimir.module];
idr.mesh.peers.${roles.cache.mimirResultsId}.dependency = true;
idr.mimir.settings.frontend = {
  cache_results = true;
  results_cache = {
    backend = "memcached";
    memcached.addresses = "dns+${config.idr.memcached-client.mimir.address}";
  };
};
```

The [query frontend](https://grafana.com/docs/mimir/latest/references/architecture/components/query-frontend/#caching)
leaves the latest ten minutes uncached by default. With `dns+`, Mimir
discovers the ready cache servers and distributes keys among them. A
running replica can still answer queries during a cache outage. At
startup it needs to resolve at least one cache server.

To reduce S3 requests for [block metadata](https://grafana.com/docs/mimir/latest/references/architecture/components/store-gateway/#metadata-cache),
use a separate Memcached service and client grant. Set
`idr.mimir.settings.blocks_storage.bucket_store.metadata_cache` like
`results_cache` above, with that client's address.

### Single instance

Omit `replicas` and the object storage settings for one instance with
local storage. Outside the mesh, put Mimir in a
[private namespace](../network/README.md) with its trusted clients.

```nix
# In the metrics role on a machine with /persist, in place of the config above
config = lib.mkIf cfg.enable {
  idr.network.namespaces."metrics-${meta.id}" = {};
  system.services."mimir-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.mimir];
    idr.network.join = "metrics-${meta.id}";
    idr.dataDirs.default = {path = "/persist/mimir-${meta.id}"; requiredMount = "/persist";};
  };
};
```

Clients in this namespace use `http://[::1]:8080`. Set
`idr.mimir.settings.limits.ruler_alertmanager_client_config.alertmanager_url`
to reach a local Alertmanager. The collector gateway and
`idr.mimir.alertmanager` use the mesh.

### Settings and access

Use [Mimir's configuration fields](https://github.com/grafana/mimir/blob/mimir-3.2.6/docs/sources/mimir/configure/configuration-parameters/index.md)
under `idr.mimir.settings`. Give a key such as `secret_access_key` a
[secret reference or source](../secrets/README.md#secrets-in-module-options).

Mimir serves its API on port 8080 by default, without authentication. A peer
that reaches the API can query and administer every tenant. Give Grafana
access through a [query gateway](../grafana/README.md#data-sources).

The collectors reach only Mimir's gateway, the sub-service `gateway` on each
replica's machine. The gateway takes only remote writes. It listens on one
port for each tenant and accepts writes to that port's tenant. The sinks
of one tenant use one port. One tenant can keep the default port
8080. Each other tenant needs a port of its own, set in its sinks' `port`.

A collector writes to the tenant `anonymous` unless its sink names another
tenant. Mimir stores any number of series per tenant by default. Set
`limits.max_global_series_per_user` to limit them. Mimir accepts samples as
old as the largest collector buffer plus 30 minutes, measured from the
tenant's newest sample.

### Rules and alerts

Every replica loads the same rules and the ruler ring assigns each group to
one replica. Sources' rules arrive through the collectors in the tenant of
each sink that receives their metrics. Add your own groups under a namespace
of your choice. In addition to [Alloy's default filesystem alerts](../alloy/README.md#alerts),
this example pages when `/p1/mimir-<role-id>` is nearly full.

```nix
# nix/role/metrics/nixos-module.nix, in the mimir service
idr.mimir.alertmanager = {
  id = top.self.idr.meta.roles.alerting.alertmanagerId;
  psk = {sopsFile = ./alerting-psk.enc.json; key = "mimir"; generate.wireguard.psk = true;};
};
idr.mimir.rules.anonymous.operations.disks.rules = [{
  alert = "DiskAlmostFull";
  expr = ''node_filesystem_avail_bytes{mountpoint="/p1/mimir-${meta.id}"} / node_filesystem_size_bytes < 0.05'';
  for = "15m";
  labels.severity = "page";
}];
```

Each [Alertmanager](../alertmanager/README.md) replica imports
`top.self.nixosConfigurations.metrics-1.config.system.services."mimir-${top.self.idr.meta.roles.metrics.id}".idr.mimir.alertmanager.module`.
Mimir discovers every ready instance of the Alertmanager service and sends
each alert to all of them.

To manage rules through Mimir's API, give `settings.ruler_storage` its own
bucket, such as `{backend = "s3"; s3.bucket_name = "mimir-rules";}` with the
common S3 settings above. Declare that bucket in Ceph too. Set
`idr.mimir.rules = lib.mkForce {}` if collectors contribute deployment-managed
rules. The ruler reads rules from one backend.

### Deployments and monitoring

A change to the package, settings or their secrets restarts replicas one at
a time. Mesh DNS publishes ready replicas. With the default replication
factor of three, writes need two ingesters in the same ring. After a full
cluster start, allow a few seconds for the ready replicas to discover one
another. A rules-only deployment takes effect at the ruler's next poll, by
default within a minute. Allow for queued mesh turns and write-ahead log
replay in the machine's
[`activationTimeout`](../../docs/deployment.md#connection-settings-and-timeouts).

When moving a replica, keep its [mesh instance name](../mesh/README.md#named-instances)
with its data. In this example, move all of `/p1/mimir-<role-id>`, including
`instance-name.json`. If the disk is lost, deploy the same role on fresh
storage. As root on a surviving replica's machine, inspect the ingester ring.

```sh
nsenter --net=/run/idr-mesh-netns/mimir-<role-id>/namespace \
  curl -gfsS -H 'Accept: application/json' 'http://[::1]:8080/ingester/ring'
```

Compare the ring's `id` values with the names in each live replica's
`instance-name.json`. Wait for the replacement to be `ACTIVE`. Stale entries
can block writes and queries even when every live replica reports ready.
If the old instance is `UNHEALTHY` and permanently retired, forget it on one
replica. Replace `i-old` with its ID and check that it disappears from the ring.

```sh
nsenter --net=/run/idr-mesh-netns/mimir-<role-id>/namespace \
  curl -gfsSL -H 'Accept: application/json' -d 'forget=i-old' 'http://[::1]:8080/ingester/ring'
```

To rotate a Ceph S3 key:

1. Deploy a second access key for the same user.
2. Once Ceph accepts it, set `idr.ceph-rgw.clients.mimir.accessKey` on
   the gateway and deploy the replicas.
3. Remove the old key after all replicas use the new one.

`systemctl status mimir-<role-id>.service` and its journal show the
instance's state. Inside the workload, `http://[::1]:8080/ready` shows
readiness.
The module declares `/metrics` on the same port through
[`idr.telemetry`](../telemetry/README.md). The telemetry proxy allows
only the scrape on that port.

Route that scrape to a Mimir tenant with [deployment-managed
rules](#rules-and-alerts). The tenant can be on this cluster. Use a
separate observer to detect a complete outage of the cluster.

The [default rules](../telemetry/README.md#alerts) in `idr-mimir` name
the reporting instance. The wait starts when the condition holds over
the rolling window.

| Alert | Condition | Window | Wait |
|---|---|---|---|
| `IdrMimirSamplesRejected` | At least 100 discarded samples for one reason | 10 min | 15 min |
| `IdrMimirPushesRejected` | A distributor or ingester rejects a write at an instance limit | 10 min | 15 min |
| `IdrMimirRequestsFailing` | At least five HTTP 5xx responses and over 5% of responses on a write or query route, excluding 4xx | 10 min | 15 min |
| `IdrMimirQueriesSlow` | Over 20% of at least 20 queries on a route take longer than ten seconds | 15 min | 15 min |
| `IdrMimirBlockUploadsFailing` | A block upload fails | 15 min | 20 min |
| `IdrMimirHeadCompactionsFailing` | An ingester fails to write recent samples to a block | 15 min | 20 min |
| `IdrMimirCompactorFailing` | At least two compactor runs fail, excluding shutdowns | 3 hours | None |
| `IdrMimirWalWritesFailing` | A write to the write-ahead log fails | 15 min | None |
| `IdrMimirWalCorrupted` | An ingester detects corruption replaying the write-ahead log | 1 hour | None |
| `IdrMimirReplicasUnhealthy` | A ring reports an unhealthy member | Latest sample | 15 min |
| `IdrMimirRuleEvaluationsFailing` | A rule evaluation fails | 15 min | 20 min |
| `IdrMimirRuleEvaluationsMissed` | A rule group misses an evaluation | 15 min | 20 min |

An ingester can reject a write even when the client sees success because
enough other replicas accepted it.

Several replicas can report the same unhealthy member. Check the rings
on the reporting machines before replacing a replica. Leave `le` and
the `exported_*` names available when choosing telemetry labels.
