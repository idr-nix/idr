## ntfy

[ntfy](https://docs.ntfy.sh/) forwards messages to subscribers of a topic.
One HTTP request to `/backups` can reach a phone, a browser and a team
chat. Each destination is optional.

### Two candidates, one active server

Enable the same `notify` role on two machines. The
[mesh singleton](../mesh/README.md#a-single-active-instance) starts one
server at a time. Both use the same mesh ID, credentials and dedicated
database on a highly available PostgreSQL cluster. The database holds
accounts, permissions, cached messages and web push subscriptions.

Give the role a [PostgreSQL client](../postgresql/README.md#a-database-for-an-application)
and publish the server through an [Envoy ingress](../envoy/README.md#gateways).
The roles declare the mesh IDs of the notification service and the backup
monitor in their [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/notify/flake-module.nix
idr.meta.roles.notify.notifyId = "8c8c8c8c8c8c";

# nix/role/monitor/flake-module.nix
idr.meta.roles.monitor.monitorId = "7d7d7d7d7d7d";
```

```nix
# nix/role/database/nixos-module.nix, in the db service
idr.postgresql.clients.notify = {
  meshId = top.self.idr.meta.roles.notify.notifyId;
  psk = {sopsFile = ./notify.enc.json; key = "psk"; generate.wireguard.psk = true;};
};
```

The monitor can publish to `backups`. Alice can read it. Keep the
monitor's credentials in their own SOPS file. Each recipient can read
every value in that file.

```nix
# In the notify role
system.services."notify-${meta.id}" = let
  db = top.self.nixosConfigurations.db1.config.system.services."db-${top.self.idr.meta.roles.database.id}";
in {
  imports = [
    top.inputs.idr.modules.service.ntfy
    db.idr.postgresql.clients.notify.module
  ];
  idr.mesh = {
    id = meta.notifyId;
    singleton.enable = true;
  };
  idr.envoy.gateways.public = {
    id = top.self.idr.meta.roles.ingress.ingressId;
    psk = {sopsFile = ./edge.enc.json; key = "psk"; generate.wireguard.psk = true;};
    ingress.tlsListeners = ["https"];
  };
  idr.ntfy = {
    postgresql.client = "notify";
    ingress.gateways = ["public"];
    settings = {
      base-url = "https://notify.example.com";
      behind-proxy = true;
      cache-duration = "24h";
      enable-login = true;
    };
    users.alice = {
      password = {
        sopsFile = ./alice.enc.json;
        key = "password";
        generate.password.length = 48;
        rotate = null;
      };
      access.backups = "read-only";
    };
    users.monitor = {
      access.backups = "write-only";
      tokens.publish = {
        sopsFile = ./monitor.enc.json;
        key = "token";
        generate.password.length = 29;
      };
    };
    clients.monitor = {
      meshId = top.self.idr.meta.roles.monitor.monitorId;
      psk = {sopsFile = ./monitor.enc.json; key = "psk"; generate.wireguard.psk = true;};
      user = "monitor";
      token = "publish";
    };
  };
};

# In the ingress service, with HTTPS and a certificate for notify.example.com
imports = [
  top.self.nixosConfigurations.notify1.config.system.services."notify-${top.self.idr.meta.roles.notify.id}".idr.envoy.gateways.public.module
];
```

Run [`idr-rotate-keys --initialize`](../../docs/key-rotation.md#generated-secrets)
and commit the encrypted changes before deploying. Give Alice her
generated password privately. IDR adds ntfy's `tk_` prefix to each
generated 29-character token.

For an external database, omit the client import. In `postgresql` replace
`client` with `host`, `database`, `user`, a [password secret](../secrets/README.md#secrets-in-module-options)
and `sslmode = "verify-full";`. The login creates and owns the tables.
Add the database host and port to the egress below and grant the egress
a route to that port. Use `rotate = null;` for a generated password
shared with a single external login.

Use [ntfy's server.yml](https://docs.ntfy.sh/config/) names with hyphens
under `settings`. Give a secret for each sensitive value, including each
native `auth-users` or `auth-tokens` entry. IDR denies access by default. For a
public read-only topic, add `settings.auth-access = ["everyone:status:read-only"];`.
The ingress sets `X-Forwarded-For` so ntfy can rate limit each visitor.
Omit `behind-proxy` if you cannot trust every direct client, here the
monitor, to supply this header.

### Publish and subscribe

ntfy reserves topic names such as `app` and `metrics`. Check
`disallowed_topics` at `/v1/config` before choosing a name.

Import the client from any machine running `notify`. This monitor reads
the token file on each request. For a program that reads it only on
reload, set `onChange = "reload";`. The default is to restart.

```nix
# In the monitor role
system.services."monitor-${meta.id}" = {config, ...}: let
  notify = top.self.nixosConfigurations.notify1.config.system.services."notify-${top.self.idr.meta.roles.notify.id}";
  client = config.idr.ntfy-client.monitor;
in {
  imports = [notify.idr.ntfy.clients.monitor.module];
  idr.mesh.id = meta.monitorId;
  idr.ntfy-client.monitor.onChange = "none";
  systemd.service.environment = {
    NTFY_URL = "http://${client.host}:${toString client.port}/backups";
    NTFY_TOKEN_FILE = client.token.path;
  };
  # ... the monitor process
};
```

The mesh encrypts the connection. In the monitor's service environment, send a
[test message](https://docs.ntfy.sh/publish/) with curl 8.3 or later.

```sh
curl --fail --variable "token@$NTFY_TOKEN_FILE" \
  --expand-header 'Authorization: Bearer {{token}}' \
  --header 'Title: Backup failed' --header 'Priority: high' \
  --data 'db-2 missed its latest backup.' "$NTFY_URL"
```

For [Alertmanager](../alertmanager/README.md#send-warnings-to-ntfy), use
the client's `alertmanagerWebhook` to publish grouped alerts and resolutions.

On [Android or iOS](https://docs.ntfy.sh/subscribe/phone/), add a
subscription to `backups` on the custom server `https://notify.example.com`.
In a [browser](https://docs.ntfy.sh/subscribe/web/), open
`https://notify.example.com/backups` and allow notifications. Sign in as
`alice` using her password on this server. Public topics need no account.
ntfy has no native OIDC sign-in.

### Background delivery

For [Web Push](https://docs.ntfy.sh/config/#web-push), give all candidates
the same key pair and HTTPS `base-url`. Add the push providers used by
your browsers to the [egress grant below](#telegram-teams-and-matrix).

```nix
# In the notify service, alongside the server settings above
idr.ntfy.webPush = {
  email = "ops@example.com";
  key.sopsFile = ./webpush.enc.json;
};
idr.envoy.gateways.outbound.egress.hosts = ["fcm.googleapis.com:443"];
```

Run the [generator](../secrets/README.md#run-a-generator-in-ci) once with
`idr-rotate-keys --only 'nix/role/notify/webpush.enc.json#vapid'`, adjusting
the path to the role. Commit the file before deploying. IDR uses
`ntfy webpush keys` and keeps the pair through ordinary key rotations.
Back up this file and the subscriptions in PostgreSQL or, for a local
server, `webpush.db` in the service's data directory. Replacing the key
requires browsers to subscribe again.

For an existing pair, omit `webPush` and supply `web-push-public-key`,
`web-push-private-key` (a secret) and `web-push-email-address` under
`settings`. In the web app enable background notifications in **Settings**.

For [instant iOS delivery](https://docs.ntfy.sh/config/#ios-instant-notifications),
set `settings.upstream-base-url = "https://ntfy.sh";` and add
`"ntfy.sh:443"` to the egress hosts below. The wake-up service gets the
message ID and a hash of the topic URL. The app fetches the actual
message from your server. Without the wake-up service, delivery can take
hours.

### Telegram, Teams and Matrix

The relay subscribes as a separate reader. People in a destination chat
need only their existing messenger. Keep the routes you need and allow
their hosts through the [egress](../envoy/README.md#gateways).

```nix
# In the notify service, written as {config, ...}: { ... }
idr.ntfy = {
  users.relay = {
    access.backups = "read-only";
    tokens.subscribe = {
      sopsFile = ./relay.enc.json;
      key = "token";
      generate.password.length = 29;
    };
  };
  relay = {
    token = config.idr.ntfy.users.relay.tokenFiles.subscribe;
    routes = {
      chat = {
        topic = "backups";
        telegram = {
          chatId = "-1001234567890";
          token = {sopsFile = ./relay.enc.json; key = "telegram";};
        };
      };
      board = {
        topic = "backups";
        teams = {
          baseUrl = "https://workflows.example.com";
          webhookPath = {sopsFile = ./relay.enc.json; key = "teams";};
        };
      };
      ops = {
        topic = "backups";
        matrix = {
          baseUrl = "https://matrix.example.com";
          roomId = "!ops:example.com";
          token = {sopsFile = ./relay.enc.json; key = "matrix";};
        };
      };
    };
  };
};
idr.envoy.gateways.outbound = {
  id = top.self.idr.meta.roles.egress.egressId;
  psk = {sopsFile = ./egress.enc.json; key = "psk"; generate.wireguard.psk = true;};
  egress.hosts = [
    "api.telegram.org:443"
    "workflows.example.com:443"
    "matrix.example.com:443"
  ];
};

# In the egress service
imports = [
  top.self.nixosConfigurations.notify1.config.system.services."notify-${top.self.idr.meta.roles.notify.id}".idr.envoy.gateways.outbound.module
];
idr.network = {
  dns.upstream = "physical";
  links.physical.routes = top.idr-lib.uplinkRoutes {
    https = {proto = "tcp"; port = 443;};
  };
};
```

- Give the [Telegram bot](https://core.telegram.org/bots/api#sendmessage)
  permission to post to the chat. Use its bot token and the chat ID.
- Create a [Teams Workflow webhook](https://support.microsoft.com/en-us/workflows/send-messages-in-teams-using-incoming-webhooks)
  that accepts anonymous POST requests and posts an Adaptive Card. Set
  `baseUrl` to its origin. Store the path starting with `/` and the full
  query string together as `webhookPath`. Treat that value as a password.
- Invite the [Matrix](../continuwuity/README.md) bot to an unencrypted room
  and have it accept. Use its access token and the room ID, including
  the leading `!`.

The relay forwards the title, message, click URL and attachment URL as
text, clipped to fit. Choose rooms whose members may see these links.
The relay retries temporary failures per route and skips permanently
rejected messages. A retry after an interruption may post twice. A Teams
acknowledgement means the workflow accepted the request.

The relay keeps its position per route and topic in PostgreSQL. Keep
route names stable. A new route starts at the current time. To recover
messages after an outage, keep caching enabled on the publisher and set
`cache-duration` longer than the outage and the time to catch up. A
backlog larger than ntfy's replay limit (10 MiB per topic) can lose
messages even within that window.

### Attachments

To accept uploads, give all candidates access to the same bucket and
set `settings.base-url` as above. Dedicate the bucket or prefix to ntfy,
which prunes unreferenced attachments. For filesystem storage, mount
the same directory on all candidates and make it a
[required mount](../systemd/README.md#data-directories-of-modular-services).
This example adds the object store to the egress grant.

```nix
# In the notify service
idr.envoy.gateways.outbound.egress.hosts = ["objects.example.com:443"];
idr.ntfy.s3 = {
  bucket = "attachments";
  region = "us-east-1";
  endpoint = "https://objects.example.com";
  accessKey = "uploader";
  secretKey = {sopsFile = ./s3.enc.json; key = "secret";};
};
```

### One server

On the mesh omit `singleton.enable`. Outside the mesh, place ntfy and
its local clients in a [private namespace](../network/README.md#place-a-service).
This instance keeps accounts and messages in SQLite. For an existing
password, use `ntfy user hash` from `pkgs.ntfy-sh` to create the bcrypt
hash and store it in `users.enc.json`.

```nix
# In the notify role, on a machine with /persist, in place of the notify service above
idr.network.namespaces."localnotify-${meta.id}" = {};
system.services."notify-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.ntfy];
  idr.network.join = "localnotify-${meta.id}";
  idr.dataDirs.default = {path = "/persist/notify-${meta.id}"; requiredMount = "/persist";};
  idr.ntfy.users.alice = {
    passwordHash = {sopsFile = ./users.enc.json; key = "alice";};
    access.backups = "read-write";
  };
};
```

Use `http://127.0.0.1:8080` in that namespace. Omit `meshId` and `psk`
for a local client and join its service to the same namespace. For a
relay with SQLite, give `idr.dataDirs.relay` its own persistent directory.
For local attachments, set `settings.attachment-cache-dir = "attachments";`
and supply `settings.base-url`. Back up the directory along with SQLite.

### Operation

Add or replace a candidate by enabling the same role with the same
database. Check ownership with
`systemctl is-active idr-mesh-active@notify-<role-id>.target`. Before
retirement stop `idr-mesh-netns@notify-<role-id>.service` on that machine.
Check that the new owner serves subscriptions before disabling the old
role. A standby with an older account declaration can take over only
once it receives the current configuration. Clients must reconnect
after a takeover or server restart. Only `log-level` and
`log-level-overrides` reload live in ntfy.

Changing the storage location does not copy data. Before switching
databases or rolling back to an earlier store, stop all candidates and
transfer the current accounts, permissions, tokens, cached messages, web
push subscriptions and relay positions. Verify that revoked credentials
are still revoked before resuming traffic.

Deploy the prepared tokens to every candidate before the first
rotation. Run `idr-rotate-keys --generated`, commit and deploy all
readers in either order. The server accepts the prepared token and
keeps the previous one for 48 hours after promotion. Finish the rollout
within that window.
[Mesh PSKs](../../docs/mesh-operations.md#rotate-a-psk) can rotate in
the same deployment.

For an external token, object key or database login, create a replacement
with the same access, including table ownership for migrations. Update
every candidate and verify delivery, upload or storage before retiring
the old credential. If the provider allows
only one at a time, coordinate the cutover. Change a user's password by
deploying the replacement and giving it to that user privately.

When retiring an account, revoke any manually issued tokens. Keep the
account with only `access."*" = "deny-all";` and no password or tokens.
Omitting a managed account would delete its preferences, so IDR refuses
that change. Removing an individual grant or managed token revokes it
at server startup.

With [monitoring](../../docs/monitoring.md), alerts cover publication
failures, latency, database availability, CPU usage and relay delivery.
For a different loopback port set `settings.metrics-listen-http`, for
example to `"[::1]:9092"`.
