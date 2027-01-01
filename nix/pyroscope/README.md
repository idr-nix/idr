## Pyroscope

[Grafana Pyroscope](https://grafana.com/oss/pyroscope/) stores the profiles that
the machines' [collectors](../alloy/README.md) send and that Grafana queries.

### Replicas with object storage

Enable the same `profiles` role on three or more machines. Every replica
accepts profiles and answers queries on port 4040. By default three
replicas also run the Raft metastore. Two of the three voters can keep
serving after one stops. Create an S3 bucket through the storage role
and use it for this Pyroscope cluster. The `profiles` role declares the mesh
IDs of Pyroscope and of its sub-service `gateway` in its
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/profiles/flake-module.nix
idr.meta.roles.profiles.pyroscopeId = "aaaaaaaaaaaa";
idr.meta.roles.profiles.pyroscopeGatewayId = "aaaaaaaaaaab";
```

```nix
# nix/role/profiles/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.profiles;
  cfg = config.idr.roles.${meta.name};
  roles = top.self.idr.meta.roles;
  s3 = top.self.nixosConfigurations.gateway-a.config.system.services."s3-${roles.gateway.id}";
  rgw = top.self.nixosConfigurations.storage-a.config.system.services."ceph-${roles.storage.id}".idr.ceph.cluster.rgw;
  accessKey = "PYROSCOPEPROFILES001";
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the profile store role";

  config = lib.mkIf cfg.enable {
    system.services."pyroscope-${meta.id}" = {
      imports =
        [
          top.inputs.idr.modules.service.pyroscope
          s3.idr.mesh.peers.${meta.pyroscopeId}.module
        ]
        ++ top.idr-lib.alloy.sinkModules {
          service = "alloy-${roles.monitoring.id}";
          sink = "profiles";
          id = meta.pyroscopeGatewayId;
        } top.self.nixosConfigurations;

      idr.dataDirs.default = {
        path = "/p1/pyroscope-${meta.id}";
        requiredMount = true;
      };
      idr.mesh.id = meta.pyroscopeId;
      idr.pyroscope = {
        gateway.id = meta.pyroscopeGatewayId;
        replicas = {
          enable = true;
          psk = {sopsFile = ./profiles.enc.json; key = "replica-psk"; generate.wireguard.psk = true;};
        };
        settings = {
          metastore.raft.bootstrap_expect_peers = 3;
          storage = {
            backend = "s3";
            s3 = {
              endpoint = "${roles.gateway.s3Id}.mesh:${toString s3.idr.ceph-rgw.port}";
              insecure = true;
              bucket_lookup_type = "path-style";
              bucket_name = "profiles";
              access_key_id = accessKey;
              secret_access_key = rgw.users.pyroscope.keys.${accessKey};
            };
          };
          limits.retention_period = "14d";
        };
      };
    };
    disko.devices.zpool.p1.datasets."pyroscope-${meta.id}".type = "zfs_fs";
  };
}
```

With a [Ceph RADOS gateway](../ceph/README.md#rados-gateways), give the
Pyroscope user a key and ownership of the bucket. The profiles role imports
the RADOS gateway's peer module for access.

```nix
# In the storage role's ceph service
idr.ceph.cluster.rgw = {
  endpoint = "http://${top.self.idr.meta.roles.gateway.s3Id}.mesh";
  users.pyroscope = {
    display_name = "Pyroscope";
    keys.PYROSCOPEPROFILES001 = {sopsFile = ./profiles.enc.json; key = "s3"; generate.password.length = 40; rotate = null;};
  };
  buckets.profiles.owner = "pyroscope";
};

# In the gateway role's s3 service, written as {config, ...}: { ... }
idr.mesh.peers.${top.self.idr.meta.roles.profiles.pyroscopeId} = {
  psk = {sopsFile = ./profiles.enc.json; key = "gateway-psk"; generate.wireguard.psk = true;};
  inbound.rgw = {proto = "tcp"; inherit (config.idr.ceph-rgw) port;};
};
```

Start with fresh state on at least `metastore.raft.bootstrap_expect_peers`
machines. The first that many to start become the voters, once every
replica registered in the mesh has started. The mesh records
their names once in the shared value `pyroscope-voters`, and each replica
keeps a copy with its data to restore a lost record from. Keep the count and
the ports for gossip (TCP 7946), gRPC (TCP 9095) and Raft (TCP 9099) fixed
across replicas. For an existing cluster, have all original voters online
when first adopting shared membership and add new machines only after the
list is recorded.

To add ingestion, query and compaction capacity, start more VMs with
the same configuration and fresh storage. They use the existing metastore.
A voter that goes offline keeps its place. Before retiring a replica,
compare its name with the voter list. For the service above, run these commands
as root, with Pyroscope's mesh ID as `<id>`.

```console
# cat /p1/pyroscope-<role-id>/instance-name.json
# nsenter --target "$(systemctl show -P MainPID pyroscope-<role-id>.service)" --mount cat /run/idr-mesh/shared/<id>/pyroscope-voters.json
```

If the name is absent from the voter list, stop the service and remove
the role.

Keep each replica's persistent mesh name with its data. The bucket holds
profiles and the voters' local Raft state holds their index. To replace
a voter, stop the old instance and restore its entire data directory,
including `instance-name.json`. A VM with a fresh name cannot replace a
missing vote. Mesh IP changes leave membership intact.

### Send and query profiles

The [collectors' role](../alloy/README.md#a-collector-on-every-machine) names
the store as a sink and routes profiles to it.

```nix
# nix/role/monitoring/nixos-module.nix, in the alloy service
idr.alloy.sinks.profiles = {
  kind = "pyroscope";
  id = top.self.idr.meta.roles.profiles.pyroscopeGatewayId;
  psk = {sopsFile = ./pyroscope-psk.enc.json; key = "pyroscope"; generate.wireguard.psk = true;};
};
idr.alloy.routes = [{signals = ["profiles"]; to = ["profiles"];}];
```

`sinkModules` evaluates the collector machines and opens Pyroscope's gateway
to them. The gateway is the sub-service `gateway` on each replica's machine,
and the collectors reach nothing else. It takes only profiles. It listens on
one port for each tenant and accepts writes to that port's tenant. The sinks
of one tenant use one port. One tenant can keep the default port
4040. Each other tenant needs a port of its own, set in its sinks' `port`.

To query from Grafana, declare a data source of kind `pyroscope` with the same
tenant as the sink (`anonymous` by default) and a query gateway. Import its
[module](../grafana/README.md#data-sources) in the store.

Pyroscope's own port serves its whole HTTP API, tenant settings included,
without authentication.

### Settings and operation

Write [Pyroscope settings](https://github.com/grafana/pyroscope/blob/v2.4.3/docs/sources/configure-server/reference-configuration-parameters/index.md)
under `idr.pyroscope.settings`. For credentials such as `secret_access_key`,
give a SOPS source or a
[secret reference](../secrets/README.md#secrets-in-module-options).

To rotate an S3 key:

1. Add a second key in Ceph.
2. Deploy the replicas with the new key.
3. Remove the old key after all replicas use the new one.

Pyroscope retains profiles for 31 days by default. It refuses profiles more
than one hour old by default, including those from a machine whose clock is
behind. Collectors retry writes in memory and drop them when retries run out.

Changes to settings, package or secrets restart the replicas
[one at a time](../mesh/README.md#health-checks-and-rolling-restarts). While
too few voters are up for a quorum, a replica is active and waits for them.
It takes traffic once it answers `/ready`. Per-tenant limits in `runtime_config.file` are reread every ten
seconds and can be changed without restarting.

Pyroscope's [telemetry](../telemetry/README.md) comes from its admin port,
`127.0.0.1:4042` inside the workload. That port also serves `/ready` and the
object store browser. With `admin_server.mode = "disabled"`, these endpoints
move to the API port.

### Monitoring

Send the metrics to [Mimir](../mimir/README.md#rules-and-alerts).
The [default rules](../telemetry/README.md#alerts) in `idr-pyroscope`
name the machine and service. The wait starts when the condition holds
over the rolling window.

| Alert | Condition on one instance | Window | Wait |
|---|---|---|---|
| `IdrPyroscopeProfilesRejected` | At least 20 profiles discarded for one reason, excluding sampling and relabeling rules | 10 min | 15 min |
| `IdrPyroscopePushesRejected` | An instance limit causes a push to fail | 10 min | 15 min |
| `IdrPyroscopeSegmentWritesFailing` | Pyroscope fails to flush a profile, upload a segment or record its metadata | 15 min | 20 min |
| `IdrPyroscopeQueriesFailing` | At least five HTTP 5xx responses and over 5% of responses on a query route, excluding 4xx | 10 min | 15 min |
| `IdrPyroscopeQueriesSlow` | Over half of at least 20 successful queries on a route take longer than ten seconds | 15 min | 15 min |

With IDR-managed voters, send every replica's metrics to the same Mimir
tenant. `IdrPyroscopeLeaderMissing` fires after five minutes without a
replica reporting itself as the metastore's Raft leader. The last sample
counts for up to two minutes if a voter stops reporting. Check the
voters and their collectors, including the route to Mimir.

This rule belongs to `idr-pyroscope-metastore-<mesh ID>` and uses the
label `idr_pyroscope_cluster`. With explicit `metastore.raft.bootstrap_peers`,
monitor the voters you chose. Leave `idr_pyroscope_cluster`, `le` and the
`exported_*` names available when choosing telemetry labels.

### Single instance

Omit `replicas` and `settings.storage` to run one instance on its local
filesystem. Keep `idr.mesh.id` for the mesh integrations above. Outside the
mesh, put Pyroscope and trusted clients in a private
[network namespace](../network/README.md#place-a-service).

```nix
# In the profiles role on a machine with /persist, in place of the config above
config = lib.mkIf cfg.enable {
  idr.network.namespaces."profiles-${meta.id}" = {};
  system.services."pyroscope-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.pyroscope];
    idr.network.join = "profiles-${meta.id}";
    idr.dataDirs.default = {path = "/persist/pyroscope-${meta.id}"; requiredMount = "/persist";};
  };
};
```

Clients in `profiles-<role-id>` use `http://127.0.0.1:4040` with their tenant
in `X-Scope-OrgID`. Anyone in the namespace can access every tenant and the
admin port.
