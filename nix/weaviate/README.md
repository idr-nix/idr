## Weaviate

For high availability, run [Weaviate](https://docs.weaviate.io/weaviate)
on three machines in the [service mesh](../mesh/README.md). Enable
the same `catalog` role on each. The `admin` client manages collections
and access, and `search` queries the vectors stored in `Notes`. The roles
declare their services' mesh IDs in their
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/catalog/flake-module.nix
idr.meta.roles.catalog.catalogId = "aaaaaaaaaaaa";

# nix/role/admin/flake-module.nix
idr.meta.roles.admin.adminId = "bbbbbbbbbbbb";

# nix/role/search/flake-module.nix
idr.meta.roles.search.searchId = "cccccccccccc";
```

```nix
# In the catalog role
config = lib.mkIf cfg.enable {
  disko.devices.zpool.p1.datasets."catalog-${meta.id}".type = "zfs_fs";
  system.services."catalog-${meta.id}" = {config, ...}: {
    imports = [top.inputs.idr.modules.service.weaviate];
    idr.mesh.id = meta.catalogId;
    idr.dataDirs.default = {path = "/p1/catalog-${meta.id}"; requiredMount = true;};
    idr.weaviate = {
      cluster = {
        enable = true;
        voters = 3;
        psk = {sopsFile = ./members.enc.json; key = "psk"; generate.wireguard.psk = true;};
      };
      settings = {
        AUTHORIZATION_RBAC_ROOT_USERS = "catalog-admin";
        AUTOSCHEMA_ENABLED = false;
      };
      clients.admin = {
        meshId = top.self.idr.meta.roles.admin.adminId;
        user = "catalog-admin";
        psk = {sopsFile = ./admin.enc.json; key = "psk"; generate.wireguard.psk = true;};
        keys.first = {sopsFile = ./admin.enc.json; key = "api-key"; generate.random = {};};
      };
      clients.search = {
        meshId = top.self.idr.meta.roles.search.searchId;
        psk = {sopsFile = ./search.enc.json; key = "psk"; generate.wireguard.psk = true;};
        keys.first = {sopsFile = ./search.enc.json; key = "api-key"; generate.random = {};};
      };
      provision = {
        apiKey = config.idr.weaviate.clients.admin.keys.first;
        strict = false;
        interval = 300;
        collections.Notes = {
          vectorizer = "none";
          replicationConfig.factor = 3;
          properties = [{name = "title"; dataType = ["text"];}];
        };
        roles.notes-reader.permissions = [
          {action = "read_collections"; collections.collection = "Notes";}
          {action = "read_data"; data.collection = "Notes";}
        ];
        grants.db.search = ["notes-reader"];
      };
    };
  };
};
```

[Generate the keys](../secrets/README.md#generate-a-sops-value) in the
checkout. Keep a SOPS file per client. Its machines can read the whole file.

Give each member its own
[persistent directory](../systemd/README.md#data-directories-of-modular-services).
The example keeps the database under `/p1/catalog-<role-id>/data`. The
first startup waits for all `cluster.voters` members of the Raft group for
collection metadata. Keep a majority available after that.
The [replication factor](https://docs.weaviate.io/deploy/configuration/replication)
of `Notes` gives each shard three copies. Use `QUORUM` for reads and writes
to continue serving while one member is offline.

### Applications

Import the client's module from any machine running the database. Here the
search application reads connection details from its environment and the
API key from a file on each request.

```nix
# In the search role
system.services."search-${meta.id}" = {config, ...}: let
  catalog = top.self.nixosConfigurations.db1.config.system.services."catalog-${top.self.idr.meta.roles.catalog.id}";
  db = config.idr.weaviate-client.search;
in {
  imports = [catalog.idr.weaviate.clients.search.module];
  idr.mesh.id = meta.searchId;
  idr.weaviate-client.search.onChange = "none";
  # ... the search process
  systemd.service.environment = {
    WEAVIATE_HOST = db.host;
    WEAVIATE_PORT = toString db.port;
    WEAVIATE_GRPC_PORT = toString db.grpcPort;
    WEAVIATE_API_KEY_FILE = db.apiKey.path;
  };
};
```

Connect to `host` over HTTP and gRPC. Change `port` and `grpcPort` in
`idr.weaviate` to use ports other than 8080 and 50051.
The mesh encrypts both connections and resolves `host` to ready members.
Send the API key as a bearer token. By default a changed key restarts the
application. Set `onChange = "reload"` if it rereads the file on reload,
or `"none"` for a client like this one. Import
`clients.admin.module` in the administration service in the same way,
using `idr.weaviate-client.admin`. The client's name is its Weaviate
username unless `user` sets another.

Insert objects as `catalog-admin` with `POST /v1/objects`, for example
`{"class":"Notes","properties":{"title":"Map"},"vector":[1,0]}`.
As `search`, query `Notes` with a vector of the same dimension.

### Collections and access

Use the Weaviate REST API fields in `provision.collections` and
`provision.roles`. Each entry's name gives the collection's `class` or
the role's `name`. Give `apiKey` permission to read and change the managed
resources. One member applies the declarations after deployment and
checks them every `interval` seconds. Changing these declarations leaves
the database running. Applications should retry while IDR creates the
collection and grants. Omit `provision` to manage them through Weaviate.

IDR adds new properties and updates mutable settings. Migrate data to
a new collection for incompatible changes. Removing a declaration keeps
the collection, its properties and its data in either mode.

Under [role-based access control](https://docs.weaviate.io/weaviate/configuration/rbac),
`search` can read only `Notes`. Declare each user's direct roles by username
under `grants.db` or `grants.oidc`, and those of OIDC groups under
`grants.groups`. Revoke a client's roles before removing the user. For
`search`, deploy `grants.db.search = [];` and wait for revocation.
Likewise, revoke OIDC user grants before disabling OIDC.

By default, IDR manages the complete permission list of each declared role
and the direct grants of listed users and groups. Other roles and grants
remain. Set `strict = true` to revoke all other API-managed grants and
delete undeclared custom roles across the database. This mode needs a
root user's key and Weaviate namespaces disabled. Assign `viewer` and
`admin` through `grants`. Keep `root` and `read-only` in `settings`.
Built-in roles and these settings remain in either mode. Wildcard
permissions can still cover undeclared collections.

### Settings and key rotation

Use Weaviate's [environment variables](https://docs.weaviate.io/deploy/configuration/env-vars)
under `idr.weaviate.settings` and `idr.weaviate.package` for a compatible
server build. Configure other [authentication methods](https://docs.weaviate.io/deploy/configuration/authentication)
in `settings`. For OIDC, set `AUTHENTICATION_OIDC_JWKS_URL` alongside
the issuer so startup can proceed without discovery. Reserve `catalog-admin`
at the issuer too. `AUTHORIZATION_RBAC_ROOT_USERS` grants root to matching
names under both authentication methods. Give peers without `clients`
entries explicit [mesh access](../mesh/README.md#firewall).

Give a secret in place of a sensitive value. For example, to let a
collection use a remote vectorizer through an [Envoy egress](../envoy/README.md#gateways),
extend the database service as follows.

```nix
# In the catalog service
imports = [
  top.inputs.idr.modules.service.weaviate
  top.inputs.idr.modules.service.envoy-gateways
];
idr.weaviate.settings = {
  ENABLE_MODULES = "text2vec-openai";
  OPENAI_APIKEY = {sopsFile = ./provider.enc.json; key = "api-key";};
};
idr.envoy.gateways.provider = {
  id = top.self.idr.meta.roles.egress.egressId;
  psk = {sopsFile = ./egress.enc.json; key = "psk"; generate.wireguard.psk = true;};
  egress.hosts = ["api.openai.com:443"];
};
```

Import the `catalog` service's `idr.envoy.gateways.provider.module` on the gateway
and give it DNS and a route to the provider. Select `text2vec-openai`
as the collection's vectorizer. When changing the provider key, keep
the old one valid until all members have restarted with the new one.

Weaviate reads its settings and keys at startup. For a client key with
`generate.random` or `generate.password`, each member accepts the current
and prepared keys for the same user. Deploy this configuration everywhere
before the first [rotation](../../docs/key-rotation.md#generated-secrets).
Each promotion then takes one deployment of all members and clients in
any order. Finish within 48 hours of promotion. Members keep accepting
the old key until they restart by turns at the end of that interval.
Applications and the provisioner use only the current key.
IDR requests each expiry restart once. Verify that the old key receives
HTTP 401 on each member. On a member that still accepts it, run
`systemctl restart catalog-<role-id>` once the others are ready.

For a raw `AUTHENTICATION_APIKEY_ALLOWED_KEYS` list, stage both keys
before switching callers. For `CLUSTER_BASIC_AUTH_PASSWORD`, keep
`rotate = null` and arrange a maintenance window for replacement.

For a manual key change, deploy the database and the application together
at each step.

1. Add `clients.search.keys.second` with a fresh secret and set
   `clients.search.activeKey = "first";`. Wait for every database member
   to return to service with both keys.
2. Set `activeKey = "second";` and wait for every search instance to use
   the new key successfully. When rotating `admin` instead, also point
   `provision.apiKey` at `config.idr.weaviate.clients.admin.keys.second`.
3. Remove `keys.first` and `activeKey`. Once all database members have
   restarted, the first key no longer works.

Deployments [restart members by turns](../mesh/README.md#health-checks-and-rolling-restarts).
[Rotate mesh PSKs](../../docs/mesh-operations.md#rotate-a-psk) independently.

### Cluster membership

To add capacity, deploy the same role unchanged on a fresh VM with its
own empty persistent storage. It joins automatically as a non-voter.
Keep `cluster.voters` fixed. It places no limit on the number of machines.
Existing shards stay in place.

The mesh generates an [instance name](../mesh/README.md#named-instances)
at first start and keeps it in
`/p1/catalog-<role-id>/instance-name.json`. To choose a fixed name, give
the role an option for it and set that on the machine before first start.
Give each such instance a unique name.

```nix
# In the catalog role, in options.idr.roles.${meta.name}
instanceName = lib.mkOption {
  type = lib.types.nullOr lib.types.str;
  default = null;
  description = "Name of this machine's instance, in place of a generated one.";
};

# In the catalog service
idr.mesh.instanceName = lib.mkIf (cfg.instanceName != null) cfg.instanceName;
```

```nix
# nix/machine/db4/configuration.nix
idr.roles.${top.self.idr.meta.roles.catalog.name}.instanceName = "catalog-04";
```

Inspect `GET /v1/cluster/statistics` for Raft membership and
`GET /v1/nodes?output=verbose` for shard placement. To replace a machine,
stop its role and move the entire `/p1/catalog-<role-id>` directory to
the replacement with the same instance name before starting it. Never
give a member's name to a machine with empty storage.

To retire a member permanently, first verify that no shards or namespaces
depend on it. Weaviate 1.39.2 cannot move or copy live shard replicas over
the mesh's IPv6 addresses. If necessary, migrate the collections to
another cluster and verify them there before retiring the original.
During retirement, defer other deployments and restarts until Raft
membership is stable again.

1. For a voter, add a new member and wait until it is healthy. In the
   [shared value](../mesh/README.md#shared-values) `weaviate-voters`,
   replace only the retiring entry in `members`. Use the new member's
   `name` as the key and `storage` as its value, both from
   `/p1/catalog-<role-id>/data/.idr-weaviate.json`. Wait for the new
   revision to reach every member. Restart the new member. In
   `GET /v1/cluster/statistics`, check the leader's
   `raft.latestConfiguration`. The new member should have `suffrage` 0
   (voter).
2. Disable the retiring role. On a remaining member, run the following
   command as root, substituting the retired member's name. It uses the
   internal data port. Supply HTTP Basic credentials if configured.

   ```console
   # nsenter --net=/run/idr-mesh-netns/catalog-<role-id>/namespace curl -fsS -g --json '{"node":"retired-name"}' 'http://[::1]:7947/v1/cluster/remove'
   ```

3. Verify that the retired name is absent from Raft membership and
   all expected replicas are healthy before releasing its storage.

### Standalone

Without `cluster`, run the database on one machine and use a replication
factor of one. A restart interrupts service. Set `idr.mesh.id` to use the
mesh clients above. For a local database outside the mesh, omit the ID or
keep it with `idr.mesh.enable = false`. Put the database and its trusted
client in a private [network namespace](../network/README.md#place-a-service).

```nix
# In the catalog role, on a machine with /persist, in place of the service above
config = lib.mkIf cfg.enable {
  idr.network.namespaces."local-catalog-${meta.id}" = {};
  system.services."catalog-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.weaviate];
    idr.mesh = {id = meta.catalogId; enable = false;};
    idr.network.join = "local-catalog-${meta.id}";
    idr.dataDirs.default = {path = "/persist/catalog-${meta.id}"; requiredMount = "/persist";};
    idr.weaviate = {
      settings.AUTHORIZATION_RBAC_ROOT_USERS = "admin";
      clients.admin.keys.first = {sopsFile = ./admin.enc.json; key = "api-key"; generate.random = {};};
    };
  };
  system.services."admin-${meta.id}" = {
    imports = [config.system.services."catalog-${meta.id}".idr.weaviate.clients.admin.module];
    idr.network.join = "local-catalog-${meta.id}";
    # ... the administration process
  };
};
```

Without `meshId` and `psk`, the client's module supplies `localhost`
and its API key. Read `idr.weaviate-client.admin` as in the search example.
Only share this namespace with trusted applications. Its members can
reach Weaviate's internal listeners too.

### Monitoring

With [monitoring](../../docs/monitoring.md), the collector scrapes
Prometheus metrics per member. Default alerts cover failed scrapes,
read-only shards, slow searches, rejected memory allocations, high CPU
usage and slow or failed provisioning. Inspect
`journalctl -u catalog-<role-id>-provision` for errors applying declarations.
Set `PROMETHEUS_MONITORING_GROUP = false;` in `settings` to break
metrics down by collection and shard. `DEBUG_ENDPOINTS_ENABLED = true;`
enables profiles, and `EXPERIMENTAL_OTEL_ENABLED = true;` enables traces.
Traces can include request URLs.
