## GlitchTip

Run [GlitchTip](https://glitchtip.com/) on the [mesh](../mesh/README.md)
or as a single instance in a private namespace.
Each replica serves HTTP and processes background tasks. Give them the same
PostgreSQL database, object store, signing key and configuration.

### An HA deployment

Declare a client in a [PostgreSQL cluster](../postgresql/README.md) running
PostgreSQL 15 or newer. Use the application's mesh ID from its role's
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/errors/flake-module.nix
idr.meta.roles.errors.errorsId = "e7e7e7e7e7e7";
```

```nix
# nix/role/errors-db/nixos-module.nix, in the errors-db service
idr.postgresql = {
  clients.errors = {
    meshId = top.self.idr.meta.roles.errors.errorsId;
    psk = {sopsFile = ./errors.enc.json; key = "psk"; generate.wireguard.psk = true;};
  };
  databases.errors.extensions = ["pg_trgm"];
};
```

For shared uploads, give GlitchTip its own S3 user and bucket. In the storage
role, use the URL of the [RADOS gateway](../ceph/README.md#rados-gateways).

```nix
# nix/role/storage/nixos-module.nix, in the ceph service
idr.ceph.cluster.rgw = {
  endpoint = "http://${top.self.idr.meta.roles.gateway.s3Id}.mesh";
  users.errors.keys.GLITCHTIP00000000001 = {sopsFile = ./errors-s3.enc.json; key = "secret"; generate.password.length = 40; rotate = null;};
  buckets.errors.owner = "errors";
};
```

Declare the client on the gateway. Include every GlitchTip replica's
machine among the recipients of the S3 key and the gateway peer PSK.

```nix
# nix/role/gateway/nixos-module.nix, in the s3 service
idr.ceph-rgw.clients.errors = {
  meshId = top.self.idr.meta.roles.errors.errorsId;
  psk = {sopsFile = ./errors-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  user = "errors";
  accessKey = "GLITCHTIP00000000001";
  bucket = "errors";
};
```

Import both client modules in the application role.

```nix
# nix/role/errors/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.errors;
  cfg = config.idr.roles.${meta.name};
  inherit (top.self.idr.meta) roles;
  db = top.self.nixosConfigurations.db-1.config.system.services."errors-db-${roles.errors-db.id}";
  storage = top.self.nixosConfigurations.gateway-a.config.system.services."s3-${roles.gateway.id}";
  secret = key: {sopsFile = ./errors.enc.json; inherit key;};
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "GlitchTip";
  config = lib.mkIf cfg.enable {
    system.services."errors-${meta.id}" = {config, ...}: let
      s3 = config.idr.ceph-rgw-client.errors;
    in {
      imports = [
        top.inputs.idr.modules.service.glitchtip
        db.idr.postgresql.clients.errors.module
        storage.idr.ceph-rgw.clients.errors.module
      ];
      idr.mesh.id = meta.errorsId;
      idr.mesh.peers.${roles.ingress.ingressId}.names = ["auth.example.com"];
      idr.envoy.gateways.public = {
        id = roles.ingress.ingressId;
        psk = {sopsFile = ./ingress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        ingress.certificates = [top.config.idr.secrets."tls-${meta.id}".certificate];
      };
      idr.glitchtip = {
        port = 8000;
        settings = {
          GLITCHTIP_DOMAIN = "https://errors.example.com";
          DATABASE_URL = config.idr.postgresql-client.errors.url;
          SECRET_KEY = secret "signing" // {generate.password.length = 64;};
          AWS_S3_ENDPOINT_URL = s3.endpoint;
          AWS_STORAGE_BUCKET_NAME = s3.bucket;
          AWS_ACCESS_KEY_ID = s3.accessKey;
          AWS_SECRET_ACCESS_KEY = s3.secretKey;
          ENABLE_OBSERVABILITY_API = true;
        };
        secretKeyFallbacks = [];
        oidc = {
          issuer = "https://auth.example.com";
          clientId = "errors";
          clientSecret = secret "oidc";
        };
        provision.organizations.example = {
          name = "Example Inc.";
          members = {
            "alice@example.com" = "owner";
            "bob@example.com" = "member";
          };
          teams.backend.members = ["alice@example.com" "bob@example.com"];
          projects.orders = {
            id = 1001;
            name = "Orders service";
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
# In the ingress service
imports = [
  top.self.nixosConfigurations.errors-1.config.system.services."errors-${top.self.idr.meta.roles.errors.id}".idr.envoy.gateways.public.module
];
idr.mesh.peers.${top.self.idr.meta.roles.errors.errorsId}.inbound.https = {proto = "tcp"; port = 443;};
```

For another S3 provider, omit the Ceph client import and supply the same
AWS settings directly, with a [secret](../secrets/README.md#secrets-in-module-options)
for `AWS_SECRET_ACCESS_KEY`. Reach an external endpoint through an
[egress](../envoy/README.md#gateways).

For one instance, use the same role on one machine. To store uploads locally,
omit the AWS settings and Ceph client import and map the
[data directory](../systemd/README.md#data-directories-of-modular-services).

```nix
# In the errors service
idr.dataDirs.default = {
  path = "/persist/errors-${meta.id}";
  requiredMount = "/persist";
};
```

Use [GlitchTip environment settings](https://glitchtip.com/documentation/install/)
under `settings`. PostgreSQL holds the queue, cache and sessions by default.
To use Valkey, point every instance at the same service with `VALKEY_URL`.
Keep shared uploads and any cold storage accessible to every replica.

### Outside the mesh

Give the database one GlitchTip instance to apply its declarations. Omit
`idr.mesh.id` and the mesh clients and gateways. Here PostgreSQL and the
HTTP client share the [network namespace](../network/README.md) with
GlitchTip, which listens on port 8000.

```nix
# In the errors role, in place of the errors service above
idr.network.namespaces."errors-${meta.id}" = {};
system.services."errors-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.glitchtip];
  idr.network.join = "errors-${meta.id}";
  idr.dataDirs.default.path = "/persist/errors-${meta.id}";
  idr.glitchtip.settings = {
    GLITCHTIP_DOMAIN = "https://errors.example.com";
    SECRET_KEY = {sopsFile = ./errors.enc.json; key = "signing";};
    DATABASE_HOST = "::1";
    DATABASE_NAME = "errors";
    DATABASE_USER = "errors";
    DATABASE_PASSWORD = {sopsFile = ./errors.enc.json; key = "database";};
  };
};
```

### Login

Register the client in [Authelia](../authelia/README.md#openid-connect-and-agentgateway).
Use the digest of the application's client secret. Each side reads its own
secret file. The issuer must supply a verified email in UserInfo. With
Authelia, keep the directory's email addresses under administrator control.

```nix
# In the auth service, written as {config, ...}: { ... }
idr.secrets.errors-digest = {sopsFile = ./clients.enc.json; key = "errors";};
idr.authelia.settings.identity_providers.oidc.clients = let
  errors = top.self.nixosConfigurations.errors-1.config.system.services."errors-${top.self.idr.meta.roles.errors.id}";
in [
  (errors.idr.glitchtip.oidc.autheliaClient // {
    client_secret = config.idr.secrets.errors-digest;
    authorization_policy = "two_factor";
  })
];
```

For another issuer register `oidc.callback` as the redirect URI, use
authorization code with S256 PKCE, client secret basic, and scopes
`openid profile email`. The default OIDC frontend redirects to the issuer.
Only declared members can sign in. Members cannot change their email address
in GlitchTip. Password login, signup and password reset are disabled. Enabling
OIDC clears local passwords for declared members.
Keep the issuer accessible through a trusted gateway.

For local login omit `oidc`. On a fresh database supply the first account
before exposing the service. The initial migration reads these values once.
Remove the bootstrap settings after deployment. Further password changes
happen in GlitchTip. Configure mail for recovery.

```nix
# In the errors service
idr.glitchtip.settings = {
  INITIAL_USER_EMAIL = "alice@example.com";
  INITIAL_USER_PASSWORD = {sopsFile = ./bootstrap.enc.json; key = "password"; generate.password = {}; rotate = null;};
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
# In the orders service
systemd.service.environment.SENTRY_DSN = let
  errors = top.self.nixosConfigurations.errors-1.config.system.services."errors-${top.self.idr.meta.roles.errors.id}";
in errors.idr.glitchtip.provision.organizations.example.projects.orders.keys.production.dsn;
```

Use the [API](https://app.glitchtip.com/api/docs) inputs for alerts and
monitors. Their attribute names are their display names. Renaming a monitor
replaces it and deletes its history. Use project slugs and environment names. For a Heartbeat
monitor, take the generated heartbeat URL from GlitchTip. Email recipients
follow project subscriptions. For a webhook, keep the secret part separate.

```nix
# In the errors service, beside the email recipient above
idr.secrets.hook = {
  template = "https://notify.example.com/hooks/$TOKEN";
  secrets.TOKEN = {sopsFile = ./hook.enc.json; key = "token";};
};
idr.glitchtip.provision.organizations.example.projects.orders.alerts.errors.alertRecipients = [
  {recipientType = "webhook"; url = config.idr.secrets.hook;}
];
```

GlitchTip stores recipient settings in PostgreSQL and exposes them to users
who can read alerts. Only supply credentials those users may read. Route
external checks and notifications through an [egress](../envoy/README.md#gateways).
GlitchTip counts a target behind an egress as private, like any mesh
address, and one refused target fails the whole declaration. For such and
other private targets, scope access with the mesh firewall, then enable
`GLITCHTIP_UPTIME_ALLOW_PRIVATE_IPS` or `GLITCHTIP_ALLOW_PRIVATE_IPS`.

### Operations

A ready replica applies the current declaration every 30 seconds. Observe
`errors-<role-id>-provision.service` and the provisioning alerts. Remove a
project or organization from the declaration to retire it. The service retains
projects, organizations and events. Removing an organization revokes its
managed access. Deploy removals before retiring the last service instance.

Add or replace a replica by enabling the role. Wait for readiness before
removing the old one. Mesh rolling restarts drain requests before SIGTERM.
A crash can interrupt in-flight requests. Keep PostgreSQL backups and
corresponding object storage or local uploads. Back up before upgrades
and review upstream schema compatibility before rolling across versions.

For a rotating `generate.password` or `generate.random` signing key, IDR
gives Django the [next key](../secrets/README.md#prepare-the-next-value)
and retains the previous key. Deploy this configuration on every replica
before the first rotation. Then run `idr-rotate-keys --generated` and
deploy all replicas within 24 hours in any order.

Set `idr.glitchtip.maxSignedLifetime` to the longest session or signed
token lifetime in seconds. It defaults to the longer of `SESSION_COOKIE_AGE`
(14 days by default) and three days for account links. The previous key
remains valid for this duration plus two days for the rollout and clock
margin. Keep `rotate = null` if a custom authentication backend reads
only the current key.

For staged changes, finish each deployment before starting the next.

- For a manual signing key, add its successor to `secretKeyFallbacks`.
  Once every replica accepts it, swap it with `settings.SECRET_KEY`.
  Keep the old fallback until sessions and tokens signed before the
  last switch have expired.
- Add a second DSN and verify it by sending an event. Switch consumers.
  Remove the old key after every consumer has switched.
- Add a second S3 key for the same user. Once the store accepts it,
  switch GlitchTip to the new key and deploy all replicas. For Ceph,
  set `idr.ceph-rgw.clients.errors.accessKey` on the gateway to make the
  switch. Retire the old key once every replica can read and write
  uploads with the new key.
- Register a second OIDC client with the same callback and authorization
  policy. Once all issuer replicas accept it, switch the application's
  client ID and secret together. Verify a fresh login before retiring
  the previous registration.
