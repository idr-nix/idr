## Grafana

Run [Grafana](https://grafana.com/oss/grafana/) on the
[IDR service mesh](../mesh/README.md) or in a private network namespace.
Grafana can read the machines' telemetry from [Loki](../loki/README.md),
[Mimir](../mimir/README.md), [Tempo](../tempo/README.md) and
[Pyroscope](../pyroscope/README.md).
To export panels as PNGs, connect a
[Grafana Image Renderer](../grafana-image-renderer/README.md).

Import `modules.service.grafana` into a modular service. Write Grafana's own
configuration, `grafana.ini`, under `idr.grafana.settings`, by section and
key, as the
[documentation of the default package (13.3)](https://grafana.com/docs/grafana/v13.3/setup-grafana/configure-grafana/)
describes. Grafana listens on port 3000 of its network namespace. No mesh peer reaches
it unless its entry lists the port in `inbound`.

### Three replicas

This role runs three Grafana replicas with a shared database from IDR's
PostgreSQL cluster. It reads the four stores through their query gateways,
serves `grafana.example.com` through an [ingress](../envoy/README.md#gateways),
and signs users in with [Authelia](../authelia/README.md). The roles declare
the mesh IDs of Grafana and of the stores' query gateways in their
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/grafana/flake-module.nix
idr.meta.roles.grafana.grafanaId = "9a9a9a9a9a9a";

# nix/role/logs/flake-module.nix
idr.meta.roles.logs.lokiQueryGatewayId = "1a1a1a1a1a1b";

# nix/role/metrics/flake-module.nix
idr.meta.roles.metrics.mimirQueryGatewayId = "2b2b2b2b2b2c";

# nix/role/traces/flake-module.nix
idr.meta.roles.traces.tempoQueryGatewayId = "7e3900000003";

# nix/role/profiles/flake-module.nix
idr.meta.roles.profiles.pyroscopeQueryGatewayId = "4d4d4d4d4d4e";
```

```nix
# nix/role/grafana/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.grafana;
  cfg = config.idr.roles.${meta.name};
  inherit (top.self.idr.meta) roles;
  grafanaDb = top.self.nixosConfigurations.db-1.config.system.services."grafana-db-${roles.grafana-db.id}";
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the Grafana role";

  config = lib.mkIf cfg.enable {
    system.services."grafana-${meta.id}" = {config, ...}: let
      source = kind: id: queryGateway: let
        sopsFile = ./. + "/${kind}.enc.json";
      in {
        inherit kind id queryGateway;
        psk = {inherit sopsFile; key = "psk"; generate.wireguard.psk = true;};
        password = {inherit sopsFile; key = "password"; generate.password.length = 64;};
      };
    in {
      imports = [
        top.inputs.idr.modules.service.grafana
        grafanaDb.idr.postgresql.clients.grafana.module
      ];
      idr.mesh.id = meta.grafanaId;
      idr.envoy.gateways.public = {
        id = roles.ingress.ingressId;
        psk = {sopsFile = ./ingress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        ingress.certificates = [top.config.idr.secrets."tls-${meta.id}".certificate];
      };
      # Grafana reaches Authelia through the ingress, by its public name.
      idr.mesh.peers.${roles.ingress.ingressId}.names = ["auth.example.com"];
      idr.secrets = {
        secret-key = {sopsFile = ./grafana.enc.json; key = "secret_key"; generate.random.bytes = 32; rotate = null;};
        oidc-client = {sopsFile = ./grafana.enc.json; key = "oidc_client";};
      };
      idr.grafana = {
        replicas = {
          enable = true;
          psk = {sopsFile = ./replicas-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        };
        datasources = {
          logs = source "loki" roles.logs.lokiId roles.logs.lokiQueryGatewayId;
          metrics = source "mimir" roles.metrics.mimirId roles.metrics.mimirQueryGatewayId;
          traces = source "tempo" roles.traces.tempoId roles.traces.tempoQueryGatewayId;
          profiles = source "pyroscope" roles.profiles.pyroscopeId roles.profiles.pyroscopeQueryGatewayId;
        };
        settings = {
          database = let
            client = config.idr.postgresql-client.grafana;
          in {
            type = "postgres";
            host = "${client.host}:${toString client.port}";
            name = client.database;
            user = client.user;
            ssl_mode = "disable";
          };
          server.root_url = "https://grafana.example.com/";
          security.secret_key = config.idr.secrets.secret-key;
          "auth.generic_oauth" = {
            enabled = true;
            auto_login = true;
            name = "Authelia";
            client_id = "grafana";
            client_secret = config.idr.secrets.oidc-client;
            scopes = "openid profile email groups";
            auth_url = "https://auth.example.com/api/oidc/authorization";
            token_url = "https://auth.example.com/api/oidc/token";
            api_url = "https://auth.example.com/api/oidc/userinfo";
            use_pkce = true;
            auth_style = "InHeader";
            login_attribute_path = "preferred_username";
            groups_attribute_path = "groups";
            role_attribute_path = "contains(groups[*], 'admins') && 'Admin' || contains(groups[*], 'monitoring') && 'Viewer'";
            role_attribute_strict = true;
          };
        };
      };
    };
  };
}
```

Enable `idr.roles.${top.self.idr.meta.roles.grafana.name}.enable` on
`grafana-1`, `grafana-2` and `grafana-3`. Give all three the same
`security.secret_key` and `replicas.psk`.

The `grafana-db` service declares `idr.postgresql.clients.grafana` with the
Grafana mesh ID and a PSK. Its client module runs an Envoy on
`localhost:5432` in each Grafana workload. Envoy connects to the primary
over the encrypted mesh. To use another PostgreSQL-compatible or MySQL HA
database, configure it in `settings.database`:

- Give `database.password`, or a connection string that holds a password, as
  a secret reference.
- Set `database.type` explicitly when `database.url` is a secret reference.

The ingress role imports the gateway module that Grafana provides. It also
lets Grafana reach its HTTPS port, for Authelia.

```nix
# In the ingress service
imports = [
  top.self.nixosConfigurations.grafana-1.config.system.services."grafana-${top.self.idr.meta.roles.grafana.id}".idr.envoy.gateways.public.module
];
idr.mesh.peers.${top.self.idr.meta.roles.grafana.grafanaId}.inbound.https = {proto = "tcp"; port = 443;};
```

The ingress balances requests across healthy replicas at `server.root_url`. It
answers `404` to requests for `/metrics` below it. Sessions live in the
database, so requests can go to any replica. Unified alerting gossips silences
and notification state for Grafana-managed alerts. A network partition can
cause duplicate notifications until gossip converges again. Grafana Live needs
a shared Redis for delivery across replicas. Set `live.ha_engine = "redis"`
and `live.ha_engine_address` to use one.

A path in `server.root_url` serves Grafana below that path:

- The ingress passes on only the requests below the path.
- idr sets `server.serve_from_sub_path`.
- Grafana's health check and metrics move below the path.

To share the host with other applications, set `idr.grafana.virtualHost` to
the virtual host that the ingress role declares for the host's domains.
Grafana's routes come before the host's own routes. Applications on one host
share the browser's origin, so a script of any of them acts in Grafana as the
signed-in user.

```nix
# nix/role/grafana/nixos-module.nix, in the grafana service
# ... the instance as above, without its root_url
idr.grafana.settings.server.root_url = "https://example.com/grafana/";
idr.grafana.virtualHost = "apps";
```

### Single instance

Leave `idr.grafana.replicas.enable` off and omit `settings.database` to run
one instance on SQLite. To keep the database across boots, set
`idr.dataDirs.default.path` to the mount point of a persistent dataset and
`idr.dataDirs.default.requiredMount` to `true`. See
[service data directories](../systemd/README.md#data-directories-of-modular-services).

Outside the mesh, omit `idr.mesh.id` and join a
[private network namespace](../network/README.md). Give Grafana its own
database, since it provisions directly without a mesh lease. Use Grafana's
native `provision.datasources.datasources` for local data sources.

```nix
# In the Grafana role, in place of the grafana service above
idr.network.namespaces."charts-${meta.id}" = {};
system.services."grafana-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.grafana];
  idr.network.join = "charts-${meta.id}";
  idr.dataDirs.default.path = "/persist/grafana-${meta.id}";
  idr.grafana.settings.security = {
    secret_key = {sopsFile = ./grafana.enc.json; key = "secret_key";};
    admin_password = {sopsFile = ./grafana.enc.json; key = "admin_password";};
  };
};
```

An HTTPS proxy in `charts-<role-id>` can reach Grafana at
`http://127.0.0.1:3000`.

To move [temporary authentication data](https://grafana.com/docs/grafana/v13.3/setup-grafana/configure-grafana/#remote_cache)
out of SQLite, give Grafana a dedicated [Memcached](../memcached/README.md)
in the same private namespace. Sessions stay in SQLite. For query caches,
configure the data stores.

```nix
# In the Grafana role, with the single instance above
system.services."grafana-cache-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.memcached];
  idr.network.join = "charts-${meta.id}";
  idr.memcached.memoryMiB = 64;
};

# In the grafana service. Here config is the machine's.
idr.grafana.settings.remote_cache = {
  type = "memcached";
  connstr = "127.0.0.1:${toString config.system.services."grafana-cache-${meta.id}".idr.memcached.port}";
  encryption = true;
};
```

### Settings

idr sets `server.http_port` from `idr.grafana.port`. It also sets the paths of
Grafana's data, logs, plugins and provisioning, and `"auth.jwt"`, with which
the provisioner signs in. Grafana serves plain HTTP on every address. The mesh
encrypts its connections, and browsers' TLS ends at the ingress. These
defaults apply, and the settings replace them:

| Setting | Default |
|---|---|
| `log.mode`, `"log.console".format` | `console`, `json`: the journal keeps the logs |
| `analytics.reporting_enabled`, `analytics.check_for_updates`, `analytics.check_for_plugin_updates`, `news.news_feed_enabled`, `snapshots.external_enabled` | `false`: Grafana reaches nothing on the internet |
| `security.disable_gravatar` | `true`, for the same reason |
| `plugins.preinstall_disabled`, `plugins.public_key_retrieval_disabled` | `true` |
| `plugins.plugin_admin_enabled` | `false`: plugins come from `idr.grafana.plugins` |
| `security.cookie_secure` | `true` |
| `public_dashboards.enabled` | `false` |
| `database.high_availability` | `true` for replicas, `false` on SQLite |
| `security.disable_initial_admin_creation`, `auth.disable_login_form`, with `"auth.generic_oauth".enabled` | `true` |
| `"auth.basic".enabled`, with `"auth.generic_oauth".enabled` | `false`: no `admin` with a password |

A [secret reference](../secrets/README.md#secrets-in-module-options) can take
the place of any value, as `security.secret_key` and `client_secret` do in the
example. Grafana reads its file when it starts, without surrounding white
space. Where Grafana takes the path of a file, as in
`"auth.ldap".config_file` or `database.client_key_path`, it gets the path of
the secret's file.

Grafana installs no plugin by itself. idr installs the data source plugins of
the kinds in `datasources`. Add others in `idr.grafana.plugins`, such as
`pkgs.grafanaPlugins.grafana-lokiexplore-app`.

### Data sources

Each entry of `idr.grafana.datasources` is a data source with the entry's name
as its uid. The PSK identifies the Grafana service on the mesh. The password
identifies the data source at the query gateway. Give each data source its
own password and each backend its own SOPS file. The store's service imports
the data source's module to run the gateway alongside the store.

```nix
# nix/role/logs/nixos-module.nix, in the loki service
imports =
  [
    top.inputs.idr.modules.service.loki
    top.self.nixosConfigurations.grafana-1.config.system.services."grafana-${top.self.idr.meta.roles.grafana.id}".idr.grafana.datasources.logs.module
  ]
  ++ top.idr-lib.alloy.sinkModules {service = "alloy-${top.self.idr.meta.roles.monitoring.id}"; sink = "logs";} top.self.nixosConfigurations;
idr.mesh.id = meta.lokiId;
```

Mimir, Tempo and Pyroscope import theirs in the same way. Use a separate mesh
ID from the store and its ingest gateway. Set `tenant` to the tenant the
collectors write to. Data sources that read different tenants of one store
share its query gateway ID and use a separate `port` for each tenant.

The four stores' query gateways allow read APIs only and check and set the
tenant for each request. The [Alertmanager gateway](../alertmanager/README.md)
also allows managing silences. A data source with `queryGateway = null`
directly reaches the backend's entire API.

Administrators of another Grafana organization can add data sources that
use the same mesh identity. With `provisioning.organizations`, give every
mesh data source a `queryGateway` and a `password`. Grafana provisions these
credentials in organization 1. Restrict membership there to users who may
query its data. The gateway checks the password and removes it before
forwarding the request.

Deploy the prepared password to every gateway before the first
[rotation](../../docs/key-rotation.md#generated-secrets). Gateways accept
the current and next generated passwords and retain the previous one for
48 hours after promotion. Finish deploying all replicas during that overlap.

The data sources link the signals of one source to each other. They use the
labels `source` and `machine` that the collector puts on every signal:

- A trace leads to its logs, metrics and profiles.
- A log line's `trace_id` and a metric's exemplar lead to the trace.
- Each link leads to the first data source of the kind, by name.

Any field of an entry in Grafana's
[provisioning format](https://grafana.com/docs/grafana/v13.3/administration/provisioning/#data-sources)
goes into `settings`:

```nix
# In the grafana service, in its data source logs
settings = {
  isDefault = true;
  jsonData.maxLines = 5000;
};
```

Other data sources go into `idr.grafana.provision.datasources.datasources`, in
Grafana's own format. Declare the peers and ports that they need.

Give all replicas the same data source declarations. idr sets each data
source's `version`. The provisioner creates, updates and removes data sources
only while its declaration is current. With `prune` enabled (the default), it
removes previously provisioned data sources that the declaration drops.

### Dashboards, folders and alerting

The provisioner, a unit of Grafana's workload, applies dashboards, folders,
alerting resources, app plugin settings and correlations through Grafana's
API. On the mesh, one ready instance holds the provisioning lease and applies the
[declaration](../mesh/README.md#declarations) received last. All ready
replicas serve requests.

- A replica that a deployment did not reach applies nothing. This includes a
  deployment that changed only a secret of the data sources, alerting or
  plugins.
- A replica that restarts with an older configuration applies nothing.
- A rollback is a deployment of the older configuration, which then wins.

```nix
# nix/role/grafana/nixos-module.nix, in the grafana service
idr.secrets.hook-token = {sopsFile = ./grafana.enc.json; key = "hook_token";};
idr.grafana = {
  provisioning.folder.permissions = [{role = "Viewer"; permission = "View";}];
  folders.fleet = {
    title = "Fleet";
    permissions = [{role = "Editor"; permission = "Edit";}];
  };
  dashboards.node = {
    file = ./dashboards/node.json;
    folder = "fleet";
    inputs.metrics.datasources = ["metrics"];
  };
  provision.alerting = {
    contactPoints = [{
      orgId = 1;
      name = "operators";
      receivers = [{
        uid = "operators";
        type = "webhook";
        settings = {
          url = "https://hooks.example.com/grafana";
          authorization_credentials = config.idr.secrets.hook-token;
        };
      }];
    }];
    groups = [{orgId = 1; name = "nodes"; folder = "Fleet"; interval = "1m"; rules = [ /* ... */ ];}];
  };
};
```

- A dashboard is Grafana's classic JSON model, or a resource of
  `dashboard.grafana.app/v2beta1` or `v2`. Its uid is its attribute's name.
- Each of its `inputs` becomes a data source variable of the input's name. It
  offers the listed data sources: hidden with one, a selector with several.
  The dashboard refers to it as `${metrics}`.
- A dashboard exported for sharing, whose `__inputs` name `DS_*` variables,
  takes inputs of those names.
- A reference to another data source, or to an input that does not exist,
  fails the build.
- Folders, dashboards and the folders of alert groups go below the root folder
  `provisioning.folder`, "Provisioned", unless their `folder` or `parent` is
  null.
- Declare access for the whole tree in `provisioning.folder.permissions` and
  additional grants on individual folders. Every managed folder loses all
  undeclared direct grants, including Grafana's defaults and grants to users
  and teams. Omitting `permissions` clears them all. Inherited access and
  administrators' access remain.
- `provision.alerting` and `provision.plugins` take Grafana's provisioning
  format. Use secret references for receiver settings that Grafana redacts,
  such as a webhook password, and for entries of an app's `secureJsonData`.
  Keep correlations, templates, rules and policies free of secrets.
- The provisioner removes resources dropped from the declaration. A folder
  that still holds resources made by hand is kept where it is, with its
  access, and is no longer managed. A plugin that Grafana always enables
  stays enabled, without its secrets. The secrets of an app that is
  uninstalled together with its declaration stay in Grafana's database
  until the first pass after it is installed again.
- A setting removed from a declared alert rule, contact point, mute timing,
  plugin or correlation is withdrawn at the next pass.
- The UI shows provisioned resources as read-only. The next pass undoes API
  edits to folders and dashboards, including changes to folder permissions.
  A setting added by hand to an alerting resource stays until that
  resource's declaration changes. An app's secret entered by hand is
  cleared when the provisioner next writes the app's settings. The
  interval between passes
  is `provisioning.interval`, 10 minutes by default. A dashboard with
  `allowEdits` set keeps edits until its declaration changes.
- The build of the machine has Grafana take every resource as the unit
  would. The build fails when Grafana refuses one.

The dashboards that services declare next to their telemetry come from the
collectors' routes. The role maps each data source to the sinks whose tenant
it reads. An input of a source's dashboard then offers the data sources that
receive the input's signal:

```nix
# In the grafana service
idr.grafana = {
  inherit
    (top.idr-lib.alloy.dashboards {
      service = "alloy-${top.self.idr.meta.roles.monitoring.id}";
      datasources = {logs = "logs"; metrics = "metrics"; traces = "traces"; profiles = "profiles";};
    } top.self.nixosConfigurations)
    dashboards
    folders
    ;
};
```

The build of Grafana's machine evaluates every machine that runs the
collector. A dashboard none of whose inputs a data source of this Grafana
receives is left out. One that gets only some of its required inputs fails
evaluation. Read that tenant, or leave the dashboard out with
`exclude = ["<source>/<name>"]`. Add dashboards of the role's own beside them
with `lib.mkMerge`.

### Organizations

Set the name of organization 1, where IDR provisions the dashboards, and
create other organizations for separate teams. Map sign-ins by organization
name in the authentication settings.

```nix
# In the grafana service
idr.grafana.provisioning = {
  primaryOrganization = "Operations";
  organizations = ["Support" "Engineering"];
};
```

Omit `primaryOrganization` to keep the current name. Removing a name from
`organizations` leaves that organization, its members and data in place.

### Sign-in with Authelia

The `auth` role registers Grafana as an
[OpenID Connect client](../authelia/README.md#openid-connect-and-agentgateway).
It reads the client ID and public URL from one replica. The redirect URI
keeps any path in `server.root_url`. Grafana holds the client secret and
Authelia holds its digest and sets the sign-in policy.

```nix
# nix/role/auth/nixos-module.nix, in the auth service, written as {config, ...}: { ... }
idr.secrets.grafana-client-digest = {sopsFile = ./authelia.enc.json; key = "grafana_digest";};
idr.authelia.settings.identity_providers.oidc.clients = let
  grafana = top.self.nixosConfigurations.grafana-1.config.system.services."grafana-${top.self.idr.meta.roles.grafana.id}".idr.grafana.settings;
in [{
  inherit (grafana."auth.generic_oauth") client_id;
  client_name = "Grafana";
  client_secret = config.idr.secrets.grafana-client-digest;
  authorization_policy = "one_factor";
  redirect_uris = ["${lib.removeSuffix "/" grafana.server.root_url}/login/generic_oauth"];
  scopes = ["openid" "profile" "email" "groups"];
  require_pkce = true;
  pkce_challenge_method = "S256";
  token_endpoint_auth_method = "client_secret_basic";
}];
```

Before changing `server.root_url`, register both redirect URIs explicitly
on every Authelia replica. Return to the derived URI above once all
Grafana replicas use the new URL.

Grafana creates a user at the first sign-in, with the role that
`role_attribute_path` gives from the user's groups. It refuses a user to whom
it gives no role (`role_attribute_strict`).

### Secrets and their rotation

Grafana reads its secrets only when it starts, so a changed secret restarts
it. The provisioner reads the provisioning secrets. Changing only an alerting
or plugin secret restarts the provisioner, which writes it again on a
single instance or on the replica holding the lease.

- Keep `rotate = null` on the generated `security.secret_key`. Grafana encrypts the secrets in its
  database with it, and has no command that encrypts them again with another
  key. A deployment that changes it restarts Grafana without an error and ends
  every session.
  - Secrets that idr provisions are written again at the start and keep
    working.
  - Secrets saved through the UI or the API, such as a data source made by
    hand or a contact point, become unreadable. Enter them again.
- To replace the OIDC client secret:
  1. Give the old client its current ID explicitly in Authelia. Add a second
     client with a new ID and the new secret's digest.
  2. Once all Authelia replicas accept both clients, deploy Grafana's new
     `client_id` and `client_secret` together.
  3. Verify sign-in on every Grafana replica, then remove the old client and
     take the new client's ID from Grafana as above.

  Grafana binds OAuth state to the client secret. A sign-in that crosses
  replicas with different client secrets needs a new attempt.

### Deployments

A change of the settings, data sources, plugins, package or secrets restarts
Grafana, which answers again within seconds. Its start waits until Grafana
answers `/api/health`. The mesh drains and restarts the replicas one at a
time. A changed dashboard, folder or alerting resource restarts only the
provisioner, and the deployment waits for its first pass.

The build of the machine starts Grafana with its configuration, with stand-ins
for the secrets. The build fails when Grafana refuses the configuration or a
declared resource, or when a data source lacks its plugin.

### Monitoring

Grafana logs to the journal, as JSON. Its Prometheus metrics, at `/metrics`
on its port, are declared as the [telemetry](../telemetry/README.md) endpoint
`grafana`. The telemetry proxy allows only the scrape on that port.

The provisioner writes its state after each pass as the metrics
`idr_grafana_provision_*` of the endpoint `provision`. A standby with the
current declaration reports `current` and `success` as 1. Only a completed
application advances `last_success_timestamp_seconds`.

With Grafana's metrics enabled, route them to [Mimir](../mimir/README.md#rules-and-alerts).
The [default rules](../telemetry/README.md#alerts) in `idr-grafana`
watch each instance. The wait starts when the condition holds over
the rolling window.

| Alert | Condition | Window | Wait |
|---|---|---|---|
| `IdrGrafanaDatasourceQueriesFailing` | At least ten errors and over 10% of queries fail for a data source plugin | 15 min | 15 min |
| `IdrGrafanaDashboardsSlow` | Over 20% of at least 20 successful requests to a dashboard or panel query handler take longer than ten seconds | 15 min | 15 min |
| `IdrGrafanaRequestsFailing` | At least five HTTP 5xx responses and over 5% of responses on a handler, excluding 4xx | 10 min | 15 min |
| `IdrGrafanaRuleEvaluationsFailing` | Grafana fails to evaluate a rule it manages | 15 min | 20 min |
| `IdrGrafanaRuleEvaluationsMissed` | Grafana skips a scheduled evaluation | 15 min | 20 min |

A panel query can fail with HTTP 400 when the data source is unreachable.
The first alert counts plugin errors even then. It groups data sources
of the same type together and excludes cancellations and health checks.
The latency rule uses Grafana's classic HTTP histogram buckets. It covers
dashboard pages, `/api/dashboards/` and `/api/ds/query`. Leave `le` and
the `exported_*` names available when choosing telemetry labels.
