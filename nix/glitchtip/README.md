## GlitchTip

Run [GlitchTip](https://glitchtip.com/) on the [mesh](../mesh/README.md).
Each replica serves HTTP and processes background tasks. Give them the same
PostgreSQL database, object store, signing key and configuration.

### An HA deployment

Declare a client in a [PostgreSQL cluster](../postgresql/README.md) running
PostgreSQL 15 or newer. Use the application role's mesh ID.

```nix
# In the database role
system.services.errors-db.idr.postgresql = {
  clients.errors = {
    meshId = "aaaaaaaaaaaa";
    psk = {sopsFile = ./errors.enc.json; key = "psk";};
  };
  databases.errors.extensions = ["pg_trgm"];
};
```

Give the application its own bucket and key on a
[Ceph RADOS gateway](../ceph/README.md#gateway-accounts-roles-and-buckets).
Here the gateway serves HTTP on mesh port 80. Its peer entry admits the
application on that port with the same PSK.

```nix
# nix/role/errors/nixos-module.nix
top: {config, lib, ...}: let
  role = "errors-${(lib.importJSON ./meta.json).id}";
  db = top.self.nixosConfigurations.db-1.config.system.services.errors-db;
  secret = key: {sopsFile = ./errors.enc.json; inherit key;};
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${role}.enable = lib.mkEnableOption "GlitchTip";
  config = lib.mkIf config.idr.roles.${role}.enable {
    system.services.errors = {config, ...}: {
      imports = [
        top.inputs.idr.modules.service.glitchtip
        db.idr.postgresql.clients.errors.module
      ];
      idr.mesh.id = "aaaaaaaaaaaa";
      idr.mesh.peers."cccccccccccc".psk = secret "storage-psk";
      idr.mesh.peers."bbbbbbbbbbbb".names = ["auth.example.com"];
      idr.envoy.gateways.public = {
        id = "bbbbbbbbbbbb";
        psk = secret "ingress-psk";
        ingress.certificates = [top.config.idr.certs."tls-${(lib.importJSON ./meta.json).id}"];
      };
      idr.glitchtip = {
        port = 8000;
        settings = {
          GLITCHTIP_DOMAIN = "https://errors.example.com";
          DATABASE_URL = config.idr.postgresql-client.errors.url;
          SECRET_KEY = secret "signing";
          AWS_S3_ENDPOINT_URL = "http://cccccccccccc.mesh";
          AWS_STORAGE_BUCKET_NAME = "errors";
          AWS_ACCESS_KEY_ID = "AKIAEXAMPLE000000001";
          AWS_SECRET_ACCESS_KEY = secret "storage";
          ENABLE_OBSERVABILITY_API = true;
        };
        secretKeyFallbacks = [];
        oidc = {
          issuer = "https://auth.example.com";
          clientId = "errors";
          clientSecret = secret "oidc";
        };
        provision.organizations.example = {
          name = "Example";
          members = {
            "alice@example.com" = "owner";
            "bob@example.com" = "member";
          };
          teams.backend.members = ["alice@example.com" "bob@example.com"];
          projects.orders = {
            id = 1001;
            platform = "python";
            teams = ["backend"];
            keys.production.publicKey = "12345678123456781234567812345678";
            alerts.errors = {
              quantity = 10;
              timespanMinutes = 5;
              environments = ["production"];
              uptime = true;
              alertRecipients = [{recipientType = "email";}];
            };
          };
          monitors.orders = {
            project = "orders";
            environment = "production";
            monitorType = "GET";
            url = "https://orders.example.com/health";
            interval = 60;
            timeout = 10;
            expectedStatus = 200;
          };
        };
      };
    };
  };
}
```

Enable the role on at least two separate machines. Import the application's
[ingress module](../envoy/README.md#gateways) on the gateways. Allow the
application to reach the issuer over port 443 on the ingress.

```nix
# In the ingress role
system.services.ingress = {
  imports = [
    top.self.nixosConfigurations.errors-1.config.system.services.errors.idr.envoy.gateways.public.module
  ];
  idr.mesh.peers."aaaaaaaaaaaa".inbound.https = {proto = "tcp"; port = 443;};
};
```

For one instance, use the same role on one machine. To store uploads locally,
omit the AWS settings and storage peer and map the
[data directory](../systemd/README.md#data-directories-of-modular-services).

```nix
system.services.errors.idr.dataDirs.default = {
  path = "/persist/errors";
  requiredMount = "/persist";
};
```

Use [GlitchTip environment settings](https://glitchtip.com/documentation/install/)
under `settings`. PostgreSQL holds the queue, cache and sessions by default.
To use Valkey, point every instance at the same service with `VALKEY_URL`.
Keep shared uploads and any cold storage accessible to every replica.

### Login

Register the client in [Authelia](../authelia/README.md#openid-connect-and-agentgateway).
Use the digest of the application's client secret. Each side reads its own
secret file. The issuer must supply a verified email in UserInfo. With
Authelia, keep the directory's email addresses under administrator control.

```nix
# In the authentication role
system.services.auth = {config, ...}: let
  errors = top.self.nixosConfigurations.errors-1.config.system.services.errors;
in {
  idr.secrets.errors-digest = {sopsFile = ./clients.enc.json; key = "errors";};
  idr.authelia.settings.identity_providers.oidc.clients = [
    (errors.idr.glitchtip.oidc.autheliaClient // {
      client_secret = config.idr.secrets.errors-digest;
      authorization_policy = "two_factor";
    })
  ];
};
```

For another issuer register `oidc.callback` as the redirect URI, use
authorization code with S256 PKCE, client secret basic, and scopes
`openid profile email`. The default OIDC frontend redirects to the issuer.
Only declared members can sign in. Password login, signup and password reset
are disabled. Enabling OIDC clears local passwords for declared members.
Keep the issuer accessible through a trusted gateway.

For local login omit `oidc`. On a fresh database supply the first account
before exposing the service. The initial migration reads these values once.
Remove the bootstrap settings after deployment. Further password changes
happen in GlitchTip. Configure mail for recovery.

```nix
system.services.errors.idr.glitchtip.settings = {
  INITIAL_USER_EMAIL = "alice@example.com";
  INITIAL_USER_PASSWORD = {sopsFile = ./bootstrap.enc.json; key = "password";};
  EMAIL_HOST = "mail.example.com";
  EMAIL_PORT = 587;
  EMAIL_USE_TLS = true;
  EMAIL_HOST_USER = "errors";
  EMAIL_HOST_PASSWORD = {sopsFile = ./mail.enc.json; key = "password";};
  DEFAULT_FROM_EMAIL = "errors@example.com";
};
```

### Managing resources

Declaring an organization takes control of its memberships, invitations,
team assignments, ingestion keys, alerts and monitors. **Undeclared keys,
alerts and monitors in that organization are removed, including monitor
history.** Back up an existing installation and declare everything to keep
before enabling provisioning. Give monitors unique names within an organization
and alerts unique names within a project. For duplicates the oldest row
survives. Organization roles are `owner`, `manager`,
`admin` and `member`. Use separate organizations to isolate data. Team
membership alone does not restrict all project reads.

Derive member addresses from [team input](../../docs/team-input.md) where
available. Keep the same organization slug, project slug and numeric ID
across deployments. Generate each public key with `openssl rand -hex 16`.
An application can read its public DSN before either service starts.

```nix
# In the orders role
system.services.orders.systemd.service.environment.SENTRY_DSN = let
  errors = top.self.nixosConfigurations.errors-1.config.system.services.errors;
in errors.idr.glitchtip.provision.organizations.example.projects.orders.keys.production.dsn;
```

Use the [API](https://app.glitchtip.com/api/docs) inputs for alerts and
monitors. Their attribute names are their display names. Renaming a monitor
replaces it and deletes its history. Use project slugs and environment names. For a Heartbeat
monitor, take the generated heartbeat URL from GlitchTip. Email recipients
follow project subscriptions. For a webhook, keep the secret part separate.

```nix
system.services.errors = {config, ...}: {
  idr.secrets.hook = {
    template = "https://notify.example.com/hooks/$TOKEN";
    secrets.TOKEN = {sopsFile = ./hook.enc.json; key = "token";};
  };
  idr.glitchtip.provision.organizations.example.projects.orders.alerts.errors.alertRecipients = [
    {recipientType = "webhook"; url = config.idr.secrets.hook;}
  ];
};
```

GlitchTip stores recipient settings in PostgreSQL and exposes them to users
who can read alerts. Only supply credentials those users may read. Route
external checks and notifications through an [egress](../envoy/README.md#gateways).
For private targets scope access with the mesh firewall before enabling
`GLITCHTIP_UPTIME_ALLOW_PRIVATE_IPS` or `GLITCHTIP_ALLOW_PRIVATE_IPS`.

### Operations

A ready replica applies the current declaration every 30 seconds. Observe
`errors-provision.service` and the provisioning alerts. Remove a project
or organization from the declaration to retire it. The service retains
projects, organizations and events. Removing an organization revokes its
managed access. Deploy removals before retiring the last service instance.

Add or replace a replica by enabling the role. Wait for readiness before
removing the old one. Mesh rolling restarts drain requests before SIGTERM.
A crash can interrupt in-flight requests. Keep PostgreSQL backups and
corresponding object storage or local uploads. Back up before upgrades
and review upstream schema compatibility before rolling across versions.

Rotate credentials in stages. Finish each deployment on all affected
machines before starting the next.

- Add the new signing key to `secretKeyFallbacks`. Once every replica
  accepts it, swap it with `settings.SECRET_KEY`. Keep the old fallback
  until sessions and tokens signed before the last switch have expired.
- Add a second DSN or storage key. Verify the new DSN by sending an event
  or the storage key by reading and writing an object. Switch consumers.
  Remove the old key after every consumer has switched.
- Register a second OIDC client with the same callback and authorization
  policy. Once all issuer replicas accept it, switch the application's
  client ID and secret together. Verify a fresh login before retiring
  the previous registration.
