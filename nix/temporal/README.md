## Temporal

[Temporal](https://docs.temporal.io/) records the progress of a workflow
so it can resume after a restart or a long wait. In this example the
`ArchiveRecording` workflow transcribes a recording and waits for an editor
to approve publication. An application worker polls the `recordings` task
queue and runs the workflow and its activities. The server keeps their
history in PostgreSQL. Write the worker with a [Temporal SDK](https://docs.temporal.io/develop).
Make activities safe to retry, for example by publishing only once for a
given recording ID.

### Three replicas

Enable the same `engine` role on three machines in the
[mesh](../mesh/README.md). Use a shared, highly available
[PostgreSQL](../postgresql/README.md) cluster. Give each Temporal cluster
its own pair of databases for workflow state and for finding executions.
The roles declare their services' mesh IDs in their
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/engine/flake-module.nix
idr.meta.roles.engine.engineId = "aaaaaaaaaaaa";

# nix/role/archive/flake-module.nix
idr.meta.roles.archive.archiveId = "bbbbbbbbbbbb";

# nix/role/workflows/flake-module.nix
idr.meta.roles.workflows.workflowsId = "cccccccccccc";
```

```nix
# In the db service
idr.postgresql = {
  clients.temporal = {
    meshId = top.self.idr.meta.roles.engine.engineId;
    psk = {sopsFile = ./temporal.enc.json; key = "psk"; generate.wireguard.psk = true;};
  };
  databases.temporal_visibility.owner = "temporal";
};
```

The frontend serves applications and the Web UI on gRPC port 7233. An
[Envoy ingress](../envoy/README.md#gateways) serves both
[Authelia](../authelia/README.md) and the UI.

```nix
# In the engine role
system.services."engine-${meta.id}" = let
  db = top.self.nixosConfigurations.db1.config.system.services."db-${top.self.idr.meta.roles.db.id}";
in {
  imports = [
    top.inputs.idr.modules.service.temporal
    db.idr.postgresql.clients.temporal.module
  ];
  idr.mesh.id = meta.engineId;
  idr.mesh.peers.${top.self.idr.meta.roles.ingress.ingressId} = {
    names = ["auth.example.com"];
    psk = {sopsFile = ./edge.enc.json; key = "engine"; generate.wireguard.psk = true;};
  };
  idr.temporal = {
    postgresql.client = "temporal";
    replicas = {
      enable = true;
      psk = {sopsFile = ./replicas.enc.json; key = "psk"; generate.wireguard.psk = true;};
    };
    settings = {
      persistence.numHistoryShards = 512;
      global.authorization = {
        audience = "temporal";
        jwtKeyProvider.keySourceURIs = ["https://auth.example.com/jwks.json"];
        permissionsClaimName = "groups";
        permissionsRegex = "^temporal-(?P<namespace>.+)-(?P<role>read|write|admin)$";
      };
    };
    provision.namespaces.archive = {
      retention = "720h";
      description = "Recording archive";
      searchAttributes.RecordingId = "Keyword";
    };
    clients.archive = {
      meshId = top.self.idr.meta.roles.archive.archiveId;
      psk = {sopsFile = ./archive.enc.json; key = "psk"; generate.wireguard.psk = true;};
      namespace = "archive";
    };
    clients.ui = {
      meshId = top.self.idr.meta.roles.workflows.workflowsId;
      psk = {sopsFile = ./ui.enc.json; key = "psk"; generate.wireguard.psk = true;};
      namespace = "archive";
    };
  };
};
```

Use a separate [SOPS file](../secrets/README.md#generate-a-sops-value)
for each link. The PostgreSQL client logs in by mesh identity without
a password. Run [`idr-rotate-keys --generated`](../../docs/key-rotation.md#generated-secrets)
and deploy both ends of each [mesh link](../../docs/mesh-operations.md#rotate-a-psk)
in either order.

Choose the [history shard count](https://docs.temporal.io/temporal-service/temporal-server#what-is-a-history-shard)
before first startup. It stays fixed for the life of the database and
limits how many history processes can share the work. More shards also
cost more database operations while idle.
When sizing PostgreSQL, budget connections across replicas and services.
Limit each pool with `settings.persistence.datastores.default.sql.maxConns`
and `settings.persistence.datastores.visibility.sql.maxConns`.

### Namespaces and search

A namespace groups workflow IDs, task queues and execution history.
`archive` retains closed workflows for 30 days. Applications can supply
`RecordingId` to find executions later. Keep sensitive data out of
[search attributes](https://docs.temporal.io/search-attribute).

Specify `retention` to create a missing namespace or increase its
retention. Omit it to manage an existing namespace without creating it.
Give all replicas running `internal-frontend` the same declarations.
One applies them at deployment and checks for drift every
`provision.interval` seconds. Applications should retry while it creates
a namespace or adds a search attribute.

Before retiring a namespace or changing an attribute type or retention
manually, remove the corresponding declaration and let that deployment
finish. IDR leaves omitted namespaces and search attributes in place.
Omit `provision` to manage everything through the Temporal API.

### Workers

Import the client's module from any machine with the engine role.
Here the worker accepts its connection details in the environment and
reads the current access token from a file for each RPC. Its machine
imports `top.inputs.idr.modules.nixos.oidc-tokens`.

```nix
# In the archive role
system.services."archive-${meta.id}" = {config, ...}: let
  engine = top.self.nixosConfigurations.engine1.config.system.services."engine-${top.self.idr.meta.roles.engine.id}";
  client = config.idr.temporal-client.archive;
  token = config.idr.oidc-tokens.temporal;
in {
  imports = [
    engine.idr.temporal.clients.archive.module
    top.inputs.idr.modules.service.oidc-tokens
  ];
  idr.mesh.id = meta.archiveId;
  idr.mesh.peers.${top.self.idr.meta.roles.ingress.ingressId} = {
    names = ["auth.example.com"];
    psk = {sopsFile = ./edge.enc.json; key = "archive"; generate.wireguard.psk = true;};
  };
  idr.oidc-tokens.temporal = {
    issuer = "https://auth.example.com";
    clientId = "archive-worker";
    grant = "device_code";
    parameters.scope = "openid offline_access profile groups";
    claims.preferred_username = "archive-worker";
    files.token.template = "$ACCESS_TOKEN";
    files.cli.template = ''
      [profile.default.grpc_meta]
      authorization = "Bearer $ACCESS_TOKEN"
    '';
  };
  idr.temporal-client.archive.tokenFile = token.files.token;
  # ... the worker process
  systemd.service.environment = {
    TEMPORAL_ADDRESS = client.address;
    TEMPORAL_NAMESPACE = client.namespace;
    TEMPORAL_TOKEN_FILE = client.tokenFile.path;
    TEMPORAL_CONFIG_FILE = token.files.cli.path;
  };
};
```

The mesh resolves `client.host` to ready frontends and encrypts the
connection. `client.namespace` selects the namespace. The token grants
access. Confirm the [device code](../oidc-tokens/README.md#a-users-token-on-a-machine)
from `systemctl status archive-<role-id>-oidc-token-temporal` as `archive-worker`
on each new worker machine. IDR keeps both token files current.
For another issuer that grants the worker's groups directly to a
confidential client, use the [client credentials grant](../oidc-tokens/README.md#a-workloads-token)
instead. If your SDK caches the token at startup, add
`idr.secrets-restarts = [client.tokenFile.restartTarget];` to the service.

In the worker's namespace and environment, use the
[Temporal CLI](https://docs.temporal.io/cli/command-reference/workflow)
from `pkgs.temporal-cli` to start a workflow and inspect its history.

```sh
temporal workflow start --workflow-id archive-42 --type ArchiveRecording \
  --task-queue recordings --input '{"recordingId":"42"}' \
  --search-attribute 'RecordingId="42"'
temporal workflow show --workflow-id archive-42
```

### Web UI and OIDC

For an external Temporal frontend, omit the client module and set
`settings.temporalGrpcAddress` and `settings.defaultNamespace` directly.
Authelia and the Envoy ingress are optional. To use another OIDC issuer,
set `settings.auth.providers[].providerUrl` and register the UI there.

```nix
# In the workflows role
system.services."workflows-${meta.id}" = {config, ...}: let
  engine = top.self.nixosConfigurations.engine1.config.system.services."engine-${top.self.idr.meta.roles.engine.id}";
  client = config.idr.temporal-client.ui;
in {
  imports = [
    top.inputs.idr.modules.service.temporal-ui
    engine.idr.temporal.clients.ui.module
  ];
  idr.mesh.id = meta.workflowsId;
  idr.mesh.peers.${top.self.idr.meta.roles.ingress.ingressId}.names = ["auth.example.com"];
  idr.envoy.gateways.public = {
    id = top.self.idr.meta.roles.ingress.ingressId;
    psk = {sopsFile = ./edge.enc.json; key = "ui"; generate.wireguard.psk = true;};
  };
  idr.temporal-ui = {
    ingress.gateways = ["public"];
    settings = {
      temporalGrpcAddress = "dns:///${client.address}";
      defaultNamespace = client.namespace;
      auth.providers = [{
        type = "oidc";
        providerUrl = "https://auth.example.com";
        clientId = "temporal-ui";
        clientSecret = {
          sopsFile = ./oidc.enc.json;
          key = "secret";
          generate.password.length = 72;
          rotate = null;
        };
        callbackUrl = "https://workflows.example.com/auth/sso/callback";
        scopes = ["openid" "profile" "email" "groups"];
      }];
    };
  };
};
```

The UI takes its public domain from `callbackUrl` and sends the user's
access token with each frontend call. Keep the generated UI password
with `rotate = null` until the matching registration is replaced. Use
`authelia crypto hash generate pbkdf2 --variant sha512` with that password
at the prompt and store only the digest in Authelia's `clients.enc.json`.

```nix
# In the auth service
idr.authelia.settings.identity_providers.oidc = let
  ui = top.self.nixosConfigurations.ui1.config.system.services."workflows-${top.self.idr.meta.roles.workflows.id}";
  common = {
    claims_policy = "temporal";
    audience = ["temporal"];
    requested_audience_mode = "implicit";
    access_token_signed_response_alg = "RS256";
    authorization_policy = "two_factor";
  };
in {
  claims_policies.temporal = {
    access_token = ["groups"];
    id_token = ["preferred_username"];
  };
  clients = [
    (common // ui.idr.temporal-ui.autheliaClient // {
      client_secret = {sopsFile = ./clients.enc.json; key = "temporal-digest";};
    })
    (common // {
      client_id = "archive-worker";
      public = true;
      response_types = ["code"];
      grant_types = ["urn:ietf:params:oauth:grant-type:device_code" "refresh_token"];
      scopes = ["openid" "offline_access" "profile" "groups"];
      token_endpoint_auth_method = "none";
    })
  ];
};
```

Grant the dedicated `archive-worker` account the group
`temporal-archive-write` to start and process workflows in `archive`.
The UI needs `temporal-temporal-system-read` to list namespaces. This
grants read access to **every namespace**. Reserve it for operators.
The [server's authorizer](https://docs.temporal.io/self-hosted-guide/security)
checks the signature against the configured keys, verifies the
audience and maps groups to roles on the namespace captured by
`permissionsRegex`. Trust keys from a single issuer for that audience.
Without `global.authorization`, every frontend client has full access.

```nix
# In the ingress service. Here roles is top.self.idr.meta.roles.
imports = let
  services = machine: top.self.nixosConfigurations.${machine}.config.system.services;
in [
  (services "engine1")."engine-${roles.engine.id}".idr.mesh.peers.${meta.ingressId}.module
  (services "worker1")."archive-${roles.archive.id}".idr.mesh.peers.${meta.ingressId}.module
  (services "ui1")."workflows-${roles.workflows.id}".idr.envoy.gateways.public.module
];
idr.mesh.peers = {
  ${roles.engine.engineId}.inbound.https = {proto = "tcp"; port = 443;};
  ${roles.archive.archiveId}.inbound.https = {proto = "tcp"; port = 443;};
  ${roles.workflows.workflowsId}.inbound.https = {proto = "tcp"; port = 443;};
};
```

Serve both names over HTTPS. The UI contacts `auth.example.com` at
startup. Use a certificate trusted by these services. Run the same
`workflows` role on several machines for rolling restarts.

To rotate the UI login, generate a second password under a new SOPS key.
Register a second client ID with its digest and the same callback, claims
and access policy. Once every issuer replica accepts both registrations,
switch the UI's `clientId` and `clientSecret` together. Keep both
registrations explicit while changing the exported `autheliaClient`.
Verify new sign-ins on every UI replica before retiring the old client.
A sign-in in progress during the switch can need a retry.

When rotating the issuer's signing key, publish its successor at the JWKS
URL first. Wait for every Temporal frontend to refresh its keys (once a
minute by default) before issuing tokens with the new key. Keep the old
public key until all tokens signed with it expire.

### Operation

Start another VM with the same engine role to add capacity. Temporal
discovers peers through PostgreSQL. To replace a machine, wait for its
replacement to serve traffic before disabling the old role. Retire one
replica at a time. Keep both databases. Temporal servers need no local
workflow storage. Scale application workers independently by running
more of them on the same task queue.

Use Temporal's [server settings](https://docs.temporal.io/references/service-configuration)
in `settings`. Put secrets in place of sensitive values. Static changes
[restart replicas by turns](../mesh/README.md#health-checks-and-rolling-restarts).
Use `dynamicConfig` for live settings, for example a per-frontend request
limit. Temporal logs these values, so keep secrets out.

```nix
# In the engine service
idr.temporal.dynamicConfig."frontend.rps" = [{value = 2000;}];
```

Each replica runs all five server services. Use `services` to run a
subset and keep `internal-frontend` on replicas that manage namespaces.
For internode TLS with provisioning, supply the CA and client credentials
as files and enable server name verification. Use [generated certificates
and overlapping CA trust](../idr/certs/README.md#rotate-a-private-authority).
Set `settings.global.tls.refreshInterval = "1m";` on the server to refresh
file-based certificates in place. The UI reloads its gRPC client and mutual
TLS listener key pairs on new connections. Use `certFile` and `keyFile` at
stable paths and replace both together. The UI reads CA files and ordinary
HTTPS listener certificates at startup.

For one machine, omit `replicas`. To run outside the mesh, omit the mesh
ID or set `idr.mesh.enable = false`. Use a private
[network namespace](../network/README.md#place-a-service) with
`idr.network.join`. Omit `meshId` and `psk` for applications in that
namespace. Only share it with trusted programs, as they also reach the
internal frontend with administrative access. Give other applications
their own mesh IDs and access only to the external frontend.

For a PostgreSQL server without an IDR client, give `postgresql` the
`host`, `port`, `database`, `visibilityDatabase`, `user` and a `password` secret.
Both databases must already exist. Temporal's schema tools initialize
and upgrade them before startup, using a connection to the primary
that supports session locks. Set `postgresql.manageSchema = false` to
maintain the schemas yourself. For another store, omit `postgresql`
and configure both stores under `settings.persistence`.

PostgreSQL accepts one password per role. For a generated password use
`generate.password = {}; rotate = null;`. Give a stable `NOLOGIN` role
ownership of both databases and their schema objects. Grant each login
membership and set the owner as its default role so migrations keep that
ownership. To rotate, verify a second login on both databases, then deploy
its `user` and `password` to Temporal together. Disable the old login only
after all replicas have reconnected.

Back up both databases before a
[server upgrade](https://docs.temporal.io/self-hosted-guide/upgrade-server).
Deploy the latest patch of the current minor version, then upgrade one
minor version at a time. Allow each rollout to finish before the next.

With [monitoring](../../docs/monitoring.md), the collector scrapes
metrics on loopback port `metricsPort` and samples a fraction of new
traces set by `traceSampleRatio`. Alerts cover frontend errors, slow
workflow starts, database latency and pool use, aging task queues and
provisioning failures. Check `journalctl -u engine-<role-id>-provision` for errors
applying namespace and search attribute declarations.
