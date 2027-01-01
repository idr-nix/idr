## listmonk

[listmonk](https://listmonk.app/) manages subscribers, lists and campaigns.
In this example readers subscribe at `https://news.example.com/subscription/form`
and confirm by email. Editors open `https://news.example.com/admin` on the
office network to compose and send the newsletter.

### Two candidates, one sender

Enable the same role on two machines. A [mesh singleton](../mesh/README.md#a-single-active-instance)
runs one scheduler and sender at a time. Both candidates use the same
database on a [PostgreSQL cluster](../postgresql/README.md#high-availability),
one S3 bucket for uploads and a [KumoMTA gateway](../kumomta/README.md#applications)
for delivery. The `news` role declares its mesh ID in its
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/news/flake-module.nix
idr.meta.roles.news.newsId = "555555555555";
```

```nix
# In the db service
idr.postgresql.clients.news = {
  meshId = top.self.idr.meta.roles.news.newsId;
  psk = {sopsFile = ./news-db.enc.json; key = "psk"; generate.wireguard.psk = true;};
};

# In the mail service
idr.kumomta.clients.news = {
  meshId = top.self.idr.meta.roles.news.newsId;
  psk = {sopsFile = ./news-mail.enc.json; key = "psk"; generate.wireguard.psk = true;};
  senders = ["news@example.com"];
};
```

Use split DNS for `news.example.com`. Public DNS points to the subscriber
[ingress](../envoy/README.md#gateways) of the `ingress` role. Office DNS
points to the staff ingress of the `office-ingress` role. Both serve that
name over HTTPS.
The staff gateway also forwards TLS to `objects.example.com:443`, here at
`192.0.2.21`.

```nix
# In the news role
system.services."news-${meta.id}" = {config, ...}: let
  db = top.self.nixosConfigurations.db1.config.system.services."db-${top.self.idr.meta.roles.db.id}";
  mail = top.self.nixosConfigurations.mail1.config.system.services."mail-${top.self.idr.meta.roles.mail.id}";
  smtp = config.idr.kumomta-client.news;
in {
  imports = [
    top.inputs.idr.modules.service.listmonk
    db.idr.postgresql.clients.news.module
    mail.idr.kumomta.clients.news.module
  ];
  idr.mesh = {id = meta.newsId; singleton.enable = true;};
  idr.secrets.uploads = {sopsFile = ./uploads.enc.json; key = "secret";};
  idr.envoy.gateways = {
    public = {
      id = top.self.idr.meta.roles.ingress.ingressId;
      psk = {sopsFile = ./edge.enc.json; key = "psk"; generate.wireguard.psk = true;};
      ingress.tlsListeners = ["https"];
    };
    office = {
      id = top.self.idr.meta.roles.office-ingress.ingressId;
      psk = {sopsFile = ./office.enc.json; key = "psk"; generate.wireguard.psk = true;};
      ingress.tlsListeners = ["https"];
      egress.hosts = ["objects.example.com:443"];
    };
  };
  idr.listmonk = {
    postgresqlClient = "news";
    admin = {
      username = "editor";
      password = {
        sopsFile = ./news.enc.json;
        key = "initial-password";
        generate.password.length = 48;
        rotate = null;
      };
    };
    ingress = {
      gateways = ["public" "office"];
      adminGateways = ["office"];
    };
    settings = {
      "app.root_url" = "https://news.example.com";
      "app.from_email" = "news@example.com";
      "upload.provider" = "s3";
      "upload.s3.url" = "https://objects.example.com";
      "upload.s3.bucket" = "newsletter";
      "upload.s3.bucket_type" = "private";
      "upload.s3.public_url" = "/uploads";
      "upload.s3.aws_default_region" = "us-east-1";
      "upload.s3.aws_access_key_id" = "news";
      "upload.s3.aws_secret_access_key" = config.idr.secrets.uploads;
      smtp = [{
        enabled = true;
        inherit (smtp) host port;
        auth_protocol = "none";
        tls_type = "none";
        max_conns = 4;
        idle_timeout = "15s";
        wait_timeout = "5s";
        max_msg_retries = 2;
        msg_retry_delay = "10ms";
      }];
    };
  };
};
```

```nix
# In the ingress service of the ingress role
imports = [
  top.self.nixosConfigurations.news1.config.system.services."news-${top.self.idr.meta.roles.news.id}".idr.envoy.gateways.public.module
];
```

```nix
# In the ingress service of the office-ingress role
imports = [
  top.self.nixosConfigurations.news1.config.system.services."news-${top.self.idr.meta.roles.news.id}".idr.envoy.gateways.office.module
];
idr.network = {
  dns.upstream = "physical";
  links.physical.routes = top.idr-lib.uplinkRoutes {
    uploads = {proto = "tcp"; port = 443; destinations = ["192.0.2.21/32"];};
  };
};
```

Create the bucket and give the `news` key access to its objects. Put the
provider's secret key in `uploads.enc.json`. Media under `/uploads` is
public through listmonk even though the bucket is private.
Keep each shared PSK in a separate [SOPS file](../secrets/README.md#generate-a-sops-value).
Run [`idr-rotate-keys --initialize`](../../docs/key-rotation.md#generated-secrets),
commit the encrypted files and deploy the roles together.

On an empty database listmonk creates the schema and initial administrator.
Sign in as `editor` and change that password in listmonk. The seed is for
installation only. Remove the sample subscribers and draft campaign before
sending. Verify delivery in **Settings → SMTP** with an address you control.

The mesh encrypts submission to KumoMTA. For an external relay,
omit the mail client and set `host`, `port`, `tls_type` (e.g. `"STARTTLS"`),
`auth_protocol`, `username` and a [password secret](../secrets/README.md#secrets-in-module-options)
on the SMTP entry. Grant the egress access to that host and port.

`gateways` serves subscription and unsubscribe links, archives, media
and tracking. `adminGateways` adds the dashboard, authenticated API
and sign-in. To receive [provider bounce reports](https://listmonk.app/docs/bounces/)
enable the provider in listmonk and set `ingress.bounceGateways = ["public"];`.

### Lists and templates

Manage these in listmonk or let the active server apply declarations.
Create an [API user](https://listmonk.app/docs/roles-and-permissions/#api-users)
named `manager` in the dashboard. Give its role `lists:get_all`,
`lists:manage_all`, `templates:get` and `templates:manage` for this example.
Save the token shown once in SOPS.

```nix
# In the news service
idr.listmonk.provision = {
  username = "manager";
  token = {sopsFile = ./news.enc.json; key = "api-token";};
  lists.weekly = {
    type = "public";
    optin = "double";
    description = "Weekly product updates";
  };
  templates.newsletter.body = ''
    {{ template "content" . }}
    <p><a href="{{ UnsubscribeURL }}">Manage subscription</a></p>
  '';
};
```

The active server checks these resources every five minutes by default.
Use unique names. To rename a list or template, include its numeric ID in
the new declaration, for example `lists.digest.id = 12;`. Pick the
[opt-in policy](https://listmonk.app/docs/concepts/#list) when creating the
list. Omission leaves lists, templates and subscriptions in place.
Deploying this block sends no campaign. Subscribe a test address, follow
the confirmation link and send a test campaign with the `newsletter`
[template](https://listmonk.app/docs/templating/). Verify the unsubscribe
link before inviting readers.

### Editor sign-in with OIDC

Register `https://news.example.com/auth/oidc` with an [OIDC provider](https://listmonk.app/docs/oidc/)
and request `openid profile email`. listmonk matches accounts by email.
Use an issuer that controls those addresses. Create each editor's account
and assign roles before sign-in. This example serves [Authelia](../authelia/README.md)
through the office ingress.

```nix
# In the news service
idr.mesh.peers.${top.self.idr.meta.roles.office-ingress.ingressId}.names = ["auth.example.com"];
idr.secrets.oidc = {
  sopsFile = ./oidc.enc.json;
  key = "client";
  generate.password.length = 72;
  rotate = null;
};
idr.listmonk.settings."security.oidc" = {
  enabled = true;
  provider_url = "https://auth.example.com";
  provider_name = "Authelia";
  client_id = "newsletter";
  client_secret = config.idr.secrets.oidc;
  auto_create_users = false;
};

# In the ingress service of the office-ingress role
idr.mesh.peers.${top.self.idr.meta.roles.news.newsId}.inbound.https = {
  proto = "tcp";
  port = 443;
};

# In the auth service
idr.authelia.settings.identity_providers.oidc.clients = let
  news = top.self.nixosConfigurations.news1.config.system.services."news-${top.self.idr.meta.roles.news.id}";
in [
  (news.idr.listmonk.oidc.autheliaClient // {
    client_secret = {sopsFile = ./clients.enc.json; key = "newsletter-digest";};
    authorization_policy = "two_factor";
  })
];
```

After generating the client password, give it at the prompt of
`authelia crypto hash generate pbkdf2 --variant sha512` and save the
digest in the issuer's file.

### One server without the mesh

For one server on the mesh omit `singleton.enable`. For a private instance
without a mesh ID, join a [network namespace](../network/README.md#place-a-service)
shared with a trusted HTTP proxy. Here `/persist` is a mounted filesystem
and a [local proxy](../network/README.md#proxy-individual-sockets) gives
access to an existing PostgreSQL database at `db.internal`.

```nix
# In the news role of the standalone server
idr.network.namespaces."news-${meta.id}" = {};
system.services."news-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.listmonk];
  idr.network.join = "news-${meta.id}";
  idr.dataDirs.default = {path = "/persist/news-${meta.id}"; requiredMount = "/persist";};
  idr.listmonk = {
    config.db = {
      host = "db.internal";
      port = 5432;
      database = "newsletter";
      user = "news";
      password = {sopsFile = ./db.enc.json; key = "password";};
      ssl_mode = "verify-full";
    };
    settings."app.root_url" = "https://news.example.com";
  };
};
```

Keep `/persist/news-<role-id>/data/uploads` with the database. For a new database
add the initial `admin` from the first example and set up delivery before
accepting sign-ups. To use an external PostgreSQL primary in the mesh
example, replace the client import and `postgresqlClient` with `config.db`
and grant an egress access to the database. Use a dedicated database
owned by the configured login, with a direct connection to the primary.
Use only non-secret parameters accepted by both listmonk and `psql` in
`config.db.params`, for example `"options='-c timezone=UTC'"`.
When reusing a database, declare its `upload.provider` and match
`upload.filesystem.upload_path` and `upload.filesystem.upload_uri` to the
existing files and public URL.

### Operation

Use the [TOML](https://listmonk.app/docs/configuration/) keys under
`config` and the dashboard's dotted keys under `settings`. Each declared
key replaces its whole value, including all entries in `smtp`. Omitted
keys keep their database values. Use `staticDir` for custom assets and
email templates, `i18nDir` for translations. Protect database backups as
secrets. Deploy between campaigns. Reloading settings briefly interrupts
serving. Credential changes can restart the server. Check
`journalctl -u news-<role-id>` on the active machine after deployment. If a
running campaign prevented a reload, pause it or wait for completion,
then run `systemctl reload news-<role-id>`.

Add or replace a standby by deploying the same role with access to the
database and uploads. To retire a candidate stop
`idr-mesh-netns@news-<role-id>.service` on it and confirm
`idr-mesh-active@news-<role-id>.target` is active on the new owner before removing
the old role. Allow a brief interruption at takeover. Check delivery
logs before retrying interrupted sends. listmonk resumes running campaigns
from PostgreSQL. A crash can leave messages in the last batch unsent.

Before an [upgrade](https://listmonk.app/docs/upgrade/), pause campaigns,
stop all candidates and back up PostgreSQL and uploads together. Include
`admin` when migrating from before 4.0 to create the first administrator.
For long migrations raise both
`systemd.service.serviceConfig.TimeoutStartSec` and
`idr.mesh.singleton.healthTimeoutSeconds` beforehand. Deploy one candidate,
verify the dashboard, then update and start the others. Lower the health
timeout afterwards to shorten takeover when a running server loses health.
Set `manageSchema = false` if you manage the schema separately.

For rollback restore the matching database and uploads.
Start with `passive = true;` to suspend campaign processing while you
check scheduled sends and reapply any unsubscribes since the backup.

Use [`idr-rotate-keys --generated`](../../docs/key-rotation.md#generated-secrets)
for mesh PSKs. Replace API users, storage keys, OIDC clients and external
SMTP or database logins by provisioning a second one, deploying the new
credentials to all candidates, testing them, then retiring the old one.
Keep database ownership and privileges across login changes.

With [monitoring](../../docs/monitoring.md), watch for paused campaigns,
repeated delivery or processing errors and delayed or failed provisioning.
Restrict journal access because delivery errors can identify recipients.
