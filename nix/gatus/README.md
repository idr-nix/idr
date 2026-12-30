## Gatus

[Gatus](https://github.com/TwiN/gatus) checks endpoints and serves a
status page with their response times, uptime and incident history.

### Two candidates, one active monitor

Enable the same `status` role on two machines. Give both candidates the
same mesh ID and checks, and a dedicated database on a highly available
PostgreSQL server. The [mesh singleton](../mesh/README.md#a-single-active-instance)
runs the probes on one machine at a time. The next owner reads the existing
history from PostgreSQL.

This role checks the public checkout API once a minute. A response must
have status 200 and arrive in under 500 milliseconds. An [Envoy egress](../envoy/README.md#gateways)
with uplink DNS forwards both the probe and the connection to the external
database. Use the mesh IDs of the two services for `statusId` and `egressId`.

```nix
# In the status role
system.services.status = {
  imports = [top.inputs.idr.modules.service.gatus];
  idr.mesh = {
    id = statusId;
    singleton.enable = true;
  };
  idr.envoy.gateways.outbound = {
    id = egressId;
    psk = {sopsFile = ./outbound.enc.json; key = "psk"; generate.wireguard.psk = true;};
    egress.hosts = ["api.example.com:443" "db.example.com:5432"];
  };
  idr.gatus = {
    postgresql = {
      host = "db.example.com";
      database = "status";
      user = "status";
      password = {sopsFile = ./database.enc.json; key = "password"; generate.password = {}; rotate = null;};
      sslmode = "verify-full";
    };
    settings.endpoints = [{
      name = "Checkout";
      group = "Store";
      url = "https://api.example.com/health";
      interval = "1m";
      client.ignore-redirect = true;
      headers.X-Api-Key = {sopsFile = ./probe.enc.json; key = "checkout"; generate.random = {}; rotate = null;};
      conditions = ["[STATUS] == 200" "[RESPONSE_TIME] < 500"];
    }];
  };
};

# In the egress role
system.services.egress = {
  imports = [
    top.self.nixosConfigurations.status1.config.system.services.status.idr.envoy.gateways.outbound.module
  ];
  idr.network = {
    dns.upstream = "physical";
    links.physical.routes = top.idr-lib.uplinkRoutes {
      api = {proto = "tcp"; port = 443;};
      database = {proto = "tcp"; port = 5432;};
    };
  };
};
```

Install the [generated](../secrets/README.md#generate-a-sops-value) password
on the database role and the API key on the checkout service before the
first deployment. When the provider issues the credential, omit `generate`
and `rotate` and store the issued value in SOPS. Gatus checks both server
certificates. The database user must be able to create the tables.
For an [IDR PostgreSQL client](../postgresql/README.md#a-database-for-an-application),
import its module in `status`, replace the `postgresql` block with
`postgresql.client = "status";` and omit the external database host
and its [route](../network/README.md#route-traffic).

Use [Gatus configuration](https://github.com/TwiN/gatus/blob/v5.38.0/README.md#configuration)
as Nix attributes under `settings`, with [secrets](../secrets/README.md#secrets-in-module-options)
in place of sensitive values. IDR keeps dollar signs literal in both
settings and secrets. To send notifications directly, configure
`settings.alerting` and each endpoint's `alerts`. Grant access to any
external provider through an egress.

### Checks offered by applications

An application can offer a [mesh health check](../mesh/README.md#health-checks-and-rolling-restarts)
to Gatus. This worker serves the same path on loopback and on its mesh
interface. The [peer grant](../mesh/README.md#firewall) allows probes from
`status`. Importing the check alone grants no access.

```nix
# In the worker role
system.services.worker = {config, ...}: {
  # ... the worker process
  imports = [top.inputs.idr.modules.service.gatus-endpoints];
  idr.mesh.id = workerId;
  idr.mesh.healthChecks.ready.http = {
    port = 8081;
    path = "/health";
  };
  idr.mesh.peers.${statusId} = {
    psk = {sopsFile = ./status-worker.enc.json; key = "psk"; generate.wireguard.psk = true;};
    inbound.health = {proto = "tcp"; inherit (config.idr.mesh.healthChecks.ready.http) port;};
  };
  idr.gatus-endpoints.queue = {
    healthCheck = "ready";
    settings = {
      name = "Queue";
      group = "Store";
      interval = "1m";
    };
  };
};

# In the status role
system.services.status.imports = let
  worker = top.self.nixosConfigurations.worker1.config.system.services.worker;
in [
  worker.idr.gatus-endpoints.queue.module
  worker.idr.mesh.peers.${statusId}.module
];
```

Import the check from one replica. Gatus probes `<workerId>.mesh` and
measures the service through a ready instance. A loopback-only listener
cannot serve this probe. For HTTPS, the certificate must cover the name
Gatus uses.

`healthCheck` reuses the port and timeout for HTTP, TCP or overall gRPC
health. HTTP also reuses the path, TLS and expected status, without
following redirects. Set the Gatus interval separately. Extra
`settings.conditions` join the generated conditions. For an independent
check, omit `healthCheck` and set `settings.url` and `settings.conditions`.

If the check takes a generated secret, declare it in the
worker's `idr.secrets` and reference it from the check. Use a separate SOPS
file readable by the monitor's machines.

### Status page

The dashboard stays private until you grant access. To publish it through
an existing [Envoy ingress](../envoy/README.md#gateways), configure the
ingress's HTTPS listener with a certificate for the domain.

```nix
# In the status role
system.services.status = {
  idr.envoy.gateways.public = {
    id = ingressId;
    psk = {sopsFile = ./ingress.enc.json; key = "psk"; generate.wireguard.psk = true;};
    ingress.tlsListeners = ["https"];
  };
  idr.gatus.ingress = {
    domain = "status.example.com";
    gateways = ["public"];
    access = "public";
  };
};

# In the ingress role
system.services.ingress.imports = [
  top.self.nixosConfigurations.status1.config.system.services.status.idr.envoy.gateways.public.module
];
```

Use `public` only if all checks and their histories can be public. For a
team dashboard, use the default `access = "ext_authz";` with an
[external authorization filter](../authelia/README.md#protect-an-application)
on the ingress. Apply it to the whole site, including badges and history
that Gatus serves outside its own sign-in. The ingress serves read-only
requests and keeps `/metrics` and `/health` private.

### One instance

On the mesh, omit `singleton.enable`. To monitor an application outside
the mesh, put both services in a [private namespace](../network/README.md#place-a-service).
Here Gatus keeps its SQLite database under `/persist/status`.

```nix
# In a role on a machine with /persist
idr.network.namespaces.shop = {};
system.services.checkout.idr.network.join = "shop";
system.services.status = {
  imports = [top.inputs.idr.modules.service.gatus];
  idr.network.join = "shop";
  idr.dataDirs.default = {path = "/persist/status"; requiredMount = "/persist";};
  idr.gatus.settings = {
    storage.type = "sqlite";
    endpoints = [{
      name = "Checkout";
      url = "http://127.0.0.1:9000/health";
      interval = "1m";
      conditions = ["[STATUS] == 200"];
    }];
  };
};
```

Share this namespace only with trusted programs. They can reach the
dashboard on port 8080. Use `settings.web.port` to select another port.
The default in-memory store loses history on reload or restart.

### Changes and history

Deploy all candidates together. Running
[`idr-rotate-keys --generated`](../../docs/key-rotation.md#generated-secrets)
and deploying the result rotates the [mesh PSKs](../../docs/mesh-operations.md#rotate-a-psk)
without interrupting Gatus. Keep `rotate = null` on credentials that
need a coordinated change.

- With an IDR PostgreSQL client there is no database password to rotate.
  For an external database, grant a second login the same rights, switch
  all candidates and verify the new login is in use before retiring the old
  one. A reload after a minute clears the old entry from the private
  password file. If the provider accepts overlapping passwords for one
  login, IDR validates a new single-line password before publishing it.
  New connections read it without reloading Gatus unless the configuration
  also references TLS key files.
- Let the endpoint accept both probe keys, deploy the new key, verify
  successful probes and retire the old key. For uninterrupted monitoring,
  [inject the key at the Envoy egress](../envoy/README.md#add-an-api-key-at-the-egress).
  Gatus checks its own file every 30 seconds. Loading a new configuration,
  including a key in `headers`, briefly pauses the dashboard and probes.
- A pushed check accepts one `external-endpoints` token. Coordinate its
  replacement with the sender, and update Basic authentication clients
  together when changing their password.

Keep each endpoint's name and group stable. To pause a check, set
`enabled = false;` in its settings and keep the rest of its declaration.
To rename a check, pause the old one and add a new check with its own
history. For SQLite and PostgreSQL, IDR refuses to start or reload when
a configuration omits a stored endpoint or suite. After adding checks,
wait for all candidates to have the new configuration before relying on
takeover.
Gatus still enforces its [retention limits](https://github.com/TwiN/gatus/blob/v5.38.0/README.md#storage).

To permanently discard a check and its history, stop all candidates,
back up the database and verify the exact key. With foreign keys enabled,
remove only the retired row from `endpoints` by `endpoint_key` or from
`suites` by `suite_key`. Remove the corresponding declaration everywhere
before restarting.

To add a standby, enable the same role on another VM. To replace a machine,
add its replacement first. Before retiring a candidate, stop
`idr-mesh-netns@status.service` on it, check
`systemctl is-active idr-mesh-active@status.target` on the new owner,
then disable the old role. Keep the database.

With [monitoring](../../docs/monitoring.md), the collector scrapes
Prometheus metrics by default. If Gatus itself serves HTTPS with
`settings.web.tls`, set `idr.telemetry.metrics.gatus.tcp.tls.serverName`
to a name on the certificate. Alerts cover failing checks, slow responses,
expiring certificates and high CPU use. Silence these alerts separately
in Alertmanager during Gatus maintenance windows.
