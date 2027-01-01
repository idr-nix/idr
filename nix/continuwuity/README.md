## Matrix with Continuwuity

Choose `server_name` before the first start and keep it with the data.
This [role](../../docs/mk-role.md) gives users addresses such as
`@alice:example.com` while clients connect to `matrix.example.com`.
It uses an [Envoy gateway](../envoy/README.md#gateways) with an HTTPS
listener and certificates for both names. For [automatic takeover](#takeover-and-maintenance),
add the shared storage settings below and enable this role on every candidate.
The role declares the homeserver's mesh ID in its
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/matrix/flake-module.nix
idr.meta.roles.matrix.matrixId = "a0a0a0a0a0a0";
```

```nix
# nix/role/matrix/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
system.services."matrix-${meta.id}" = {config, ...}: let
  inherit (config.idr.continuwuity.settings.global) port;
  ingress = top.self.idr.meta.roles.ingress;
  cluster = "matrix-${meta.matrixId}";
  route = {inherit cluster; timeout = "0s";};
  prefix = path: {match.prefix = path; inherit route;};
  exact = path: {match.path = path; inherit route;};
in {
  imports = [
    top.inputs.idr.modules.service.continuwuity
    top.inputs.idr.modules.service.envoy-gateways
  ];
  idr.mesh.id = meta.matrixId;
  idr.continuwuity.settings.global = {
    server_name = "example.com";
    well_known.client = "https://matrix.example.com";
    port = 8008;
  };
  idr.mesh.peers.${ingress.ingressId}.inbound.http = {proto = "tcp"; inherit port;};
  idr.envoy.gateways.edge = {
    id = ingress.ingressId;
    psk = {sopsFile = ./edge-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
    ingress.envoy = {
      meshClusters.${cluster} = {peer = meta.matrixId; inherit port;};
      resources.routes = [{
        name = config.idr.envoy.gateways.edge.ingress.routes;
        virtual_hosts = [
          {
            name = "${cluster}-discovery";
            domains = ["example.com" "example.com:443"];
            routes = map exact ["/.well-known/matrix/client" "/.well-known/matrix/server"];
          }
          {
            name = cluster;
            domains = ["matrix.example.com" "matrix.example.com:443"];
            routes = [
              (prefix "/_matrix/")
              (exact "/.well-known/openid-configuration")
              (exact "/_continuwuity/")
            ] ++ map (path: prefix "/_continuwuity/${path}/") [
              "account" "oauth2" "oidc" "resources" "media" "3pid"
            ];
          }
        ];
      }];
    };
  };
};
```

On the gateway, take `matrix` from a machine running the role, for example
`top.self.nixosConfigurations.matrix-1.config.system.services."matrix-${top.self.idr.meta.roles.matrix.id}"`.
Import `matrix.idr.envoy.gateways.edge.module`. If `example.com` already
has a virtual host, add the two discovery routes there before its catch-all.
Preserve the original path, escapes, query and
`Authorization` header for signed Matrix requests. Set the listener's
`normalize_path` and `merge_slashes` to `false` and
`path_with_escaped_slashes_action` to `"KEEP_UNCHANGED"` on a dedicated
Matrix listener. Keep admin, metrics and LiveKit webhook endpoints private.
[Domain delegation](https://continuwuity.org/guides/delegation)

Use Continuwuity's [TOML settings](https://continuwuity.org/reference/config)
as Nix attributes. Give a [runtime secret](../secrets/README.md#secrets-in-module-options)
in place of a sensitive value or its file path, including in lists.
Changes to settings, secrets or DNS resolvers restart the homeserver.
Use `idr.continuwuity.package` for a compatible custom build.

External access requires an explicit gateway grant. IDR disables federation
and announcement checks by default. For upstream notices in the admin room,
allow HTTPS to `continuwuity.org` through the gateway and set
`idr.continuwuity.settings.global.allow_announcements_check = true;`.

### Accounts

For local accounts, read `/run/continuwuity-matrix-<role-id>/first-account-token`
as root on the active machine. Register the administrator in a Matrix
client with this single-use token. Each restart before signup replaces
the token. Registration closes after the first account by default. To
allow more accounts by invitation, set
`idr.continuwuity.settings.global.allow_registration = true;` in the `matrix`
service and issue a token with `!admin token issue --once` in the admin room.

For [delegated login](https://continuwuity.org/authentication/oidc), use
OAuth-capable clients and set the administrators explicitly. With OIDC
the module skips the first-account token. Use a directory that controls
usernames and never reassigns them. With `prompt_for_localpart = false`,
a matching username gives access to an existing account without its Matrix
password. Verify ownership before enabling OIDC and reserve server and
bridge account names in the directory.

New logins need the provider. If it is unavailable at startup or takeover,
Continuwuity retries discovery while serving existing sessions.

```nix
# In the matrix service, when the same ingress serves Authelia. The peer
# replaces the one above.
idr.mesh.peers.${ingress.ingressId} = {
  names = ["auth.example.com"];
  inbound.http = {proto = "tcp"; inherit port;};
};
idr.continuwuity.settings.global = {
  admins_list = ["@alice:example.com"];
  admins_from_room = false;
  oauth.oidc = {
    discovery_url = "https://auth.example.com";
    client_id = "matrix";
    client_secret_file = {sopsFile = ./oidc.enc.json; key = "secret";};
    prompt_for_localpart = false;
  };
};
```

Allow the Matrix peer to reach TCP 443 on the ingress. Give
[Authelia](../authelia/README.md#openid-connect-and-agentgateway) the
client secret's digest and put the username in the ID token. Deploy a
replacement secret and digest together. Sign-in can fail during the gap.

```nix
# In the auth service
idr.authelia.settings.identity_providers.oidc = {
  claims_policies.matrix.id_token = ["preferred_username" "name"];
  clients = [{
    client_id = "matrix";
    client_secret = {sopsFile = ./matrix.enc.json; key = "digest";};
    redirect_uris = ["https://matrix.example.com/_continuwuity/oidc/complete"];
    authorization_policy = "two_factor";
    token_endpoint_auth_method = "client_secret_basic";
    claims_policy = "matrix";
    scopes = ["openid" "profile"];
  }];
};
```

For password resets by email, give the gateway DNS and a route to TCP 465.
Continuwuity tests the SMTP connection at startup.

```nix
# In the matrix service
idr.envoy.gateways.edge.egress.hosts = ["mail.example.com:465"];
idr.continuwuity = {
  settings.global.smtp = {
    connection_uri = "smtps://matrix@mail.example.com:465";
    sender = "matrix@example.com";
  };
  smtpPassword = {sopsFile = ./smtp.enc.json; key = "password";};
};
```

### Federation

Keep the [server clocks synchronized](../time/README.md). If the sender's
clock lags behind the joining server's, a new message can appear to predate
the join and stay out of the receiving server's timeline.

Set `idr.forwardProxy.enable = true` on the gateway and add the following in the
Matrix role. [GOST](../gost/README.md) accepts connections on loopback.
Use `socks5://` for local resolution so Continuwuity can select the
destination via DNS SRV and verify the TLS name of the original server.

```nix
# In the matrix service
idr.network.dns.upstream = "physical";
idr.envoy.gateways.edge.egress = {
  listeners = [];
  forwardProxy = {allowPublic = true; ports = [8448]; tls = false;};
};
systemd.service.after = ["matrix-socks-${meta.id}.service"];
idr.continuwuity.settings.global = {
  allow_federation = true;
  well_known.server = "matrix.example.com:443";
  proxy.global.url = "socks5://127.0.0.1:1080";
};

# In the matrix role, config is the machine configuration.
system.services."matrix-socks-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.gost];
  idr.network.join = "matrix-${meta.id}";
  idr.gost.upstream = config.system.services."matrix-${meta.id}".idr.envoy.gateways.edge.egress.forwardProxy.url;
};
```

This allows public destinations on ports 443 and 8448. Add any other
federation ports to `ports`, or set `allPorts = true` for all public TCP
ports. For a bridge or a LiveKit API on the mesh, replace `proxy.global`
with `proxy.by_domain` and exclude each private host. This form matches
DNS names only, so federation to IP literals needs the global form.

```nix
# In the matrix service
idr.continuwuity.settings.global.proxy.by_domain = let
  inherit (top.self.idr.meta.roles) telegram media;
in [{
  url = "socks5://127.0.0.1:1080";
  exclude = ["${telegram.telegramId}.mesh" "${media.mediaId}.mesh"];
}];
```

For [mobile notifications](https://continuwuity.org/guides/push), let the
homeserver reach the push gateways registered by its clients, even when
federation is disabled. For a fixed set of push gateway names, use an
[Envoy forward proxy](../envoy/README.md#forward-proxy-for-runtime-destinations)
grant with `hostnames` and `tls = false`. Give its HTTP proxy URL to
`proxy.by_domain` with those names in `include`.

### Bridges

For [mautrix-telegram](../mautrix-telegram/README.md#homeserver-role),
import the registration generated by the bridge. The example below
shows how to declare a registration by hand for a custom bridge.

Use the bridge's [Matrix registration](https://spec.matrix.org/latest/application-service-api/#registration)
with its ID as the attribute name. Give each bridge distinct tokens, sender
and exclusive namespaces.

```nix
# In the matrix service, telegram is top.self.idr.meta.roles.telegram.
idr.mesh.peers.${telegram.telegramId} = {
  psk = {sopsFile = ./telegram-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  inbound.http = {proto = "tcp"; port = 8008;};
};
idr.continuwuity.appservices.telegram = {
  url = "http://${telegram.telegramId}.mesh:29317";
  sender_localpart = "telegrambot";
  as_token = {sopsFile = ./telegram.enc.json; key = "as_token"; generate.random.bytes = 32; rotate = null;};
  hs_token = {sopsFile = ./telegram.enc.json; key = "hs_token"; generate.random.bytes = 32; rotate = null;};
  namespaces.users = [{exclusive = true; regex = "^@telegram_.*:example[.]com$";}];
};
```

On the bridge, import `matrix.idr.mesh.peers.${meta.telegramId}.module`,
admit the homeserver to TCP 29317 and use `http://<id>.mesh:8008`, with its
mesh ID, as the homeserver URL. Use the same two token sources on both sides.
The bridge must accept the homeserver token in the `Authorization` header.
Keep the ID through endpoint or token changes to preserve queued deliveries.
Deploy token changes together. Each side accepts one value, so requests
can fail until both have switched.

For a bridge that generates a complete YAML or JSON registration, pass
its secret reference in `settings.global.appservice_registration_files.<id>`.
Admin commands still manage [database registrations](https://continuwuity.org/appservices).
To move one to Nix, drain pending deliveries, run
`!admin appservices unregister <id>`, then deploy the declaration under
that ID. Unregistering a bridge or deploying the removal of a file
registration discards its queued deliveries.

### Calls

For legacy one-to-one calls, use an [internet TURN relay](../coturn/README.md)
and share its REST secret. Set the gateway's
[`database.maxCredentialLifetime`](../coturn/README.md#rotate-a-rest-secret)
to at least `turn_ttl` so clients' credentials remain valid through rotation.

```nix
# In the matrix service
idr.secrets.turn =
  top.self.nixosConfigurations.turn-1.config.system.services."turn-${top.self.idr.meta.roles.turn.id}".idr.secrets.rest;
idr.continuwuity.settings.global = {
  turn_uris = ["turn:turn.example.com:3478?transport=udp"];
  turn_secret_file = config.idr.secrets.turn;
  turn_ttl = 86400;
};
```

For MatrixRTC, use a client such as [Element Web](../element-web/README.md#calls)
that supports sticky events and the Matrix LiveKit token endpoints.
Continuwuity checks membership and issues tokens.
Use a dedicated [LiveKit](../livekit/README.md) deployment, since automatic
room creation and webhook signing apply to the whole cluster. Set up
[public signaling and media](../livekit/README.md#signaling-and-media)
for `calls.example.com`. IDR generates one shared API secret from 32 random bytes.

```nix
# nix/role/media/flake-module.nix
idr.meta.roles.media.mediaId = "1e1e1e1e1e1e";

# In the media role
system.services."media-${meta.id}" = {config, ...}: let
  matrix = top.self.idr.meta.roles.matrix;
in {
  imports = [top.inputs.idr.modules.service.livekit];
  idr.mesh.id = meta.mediaId;
  idr.livekit = {
    clients.matrix = {
      meshId = matrix.matrixId;
      psk = {sopsFile = ./matrix-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      apiSecret = {sopsFile = ./matrix.enc.json; key = "api-secret"; generate.random.bytes = 32;};
    };
    settings = {
      room.auto_create = false;
      token_revocation.enabled = true;
      keys.matrix-events = config.idr.secrets.events;
      webhook = {
        api_key = "matrix-events";
        urls = ["http://${matrix.matrixId}.mesh:8008/_continuwuity/livekit/webhook"];
      };
    };
  };
  idr.secrets.events = {
    previousOf = config.idr.livekit.clients.matrix.apiSecret;
    retainFor = 172800;
  };
};
```

```nix
# In the matrix service's let
media = top.self.nixosConfigurations.media-1.config.system.services."media-${top.self.idr.meta.roles.media.id}";
client = config.idr.livekit-client.matrix;

# In the matrix service
imports = [media.idr.livekit.clients.matrix.module];
idr.mesh.peers.${top.self.idr.meta.roles.media.mediaId}.inbound.events = {proto = "tcp"; port = 8008;};
idr.secrets.events = media.idr.livekit.clients.matrix.apiSecret;
idr.secrets.previous = {previousOf = config.idr.secrets.events; retainFor = 432000;};
idr.continuwuity.settings.global.matrix_rtc.livekit = {
  url = "wss://calls.example.com";
  api_url = client.url;
  api_key = client.apiKey;
  api_secret_file = client.apiSecret;
  webhook_api_key = "matrix-events";
  webhook_secret_files = [config.idr.secrets.events config.idr.secrets.previous];
};
```

Keep the webhook reachable over the mesh so Continuwuity can remove
participants who leave a room. Remote users publish through their own SFU
by default. Set `allow_remote_publishing = true` in `matrix_rtc.livekit`
to let them publish here.

[Rotate the API secret](../livekit/README.md#key-rotation) with `idr-rotate-keys --generated`
and deploy every candidate and server within 24 hours, in either order.
Here LiveKit signs webhooks with the retained value for two days and
Continuwuity accepts both values for five days. Size the first interval
to cover deployment skew and the second to also cover that interval,
LiveKit drains and pending deliveries. Keep the same machines through
rotation and wait for all old keys to retire before rotating again.

### Takeover and maintenance

For [automatic takeover](../mesh/README.md#a-single-active-instance),
use one exclusive [Ceph RBD](../ceph/README.md) image and a separate
storage mesh ID. Here `ceph` is the service on a storage machine, such as
`top.self.nixosConfigurations.storage-1.config.system.services."ceph-${top.self.idr.meta.roles.storage.id}"`.
Keep the service names, IDs, secrets, image and numeric account IDs
identical across candidates.

```nix
# nix/role/matrix/flake-module.nix
idr.meta.roles.matrix.storageId = "a1a1a1a1a1a1";

# nix/role/matrix/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
users.groups."matrix-${meta.id}".gid = 15103;
users.users."matrix-${meta.id}" = {isSystemUser = true; uid = 15103; group = "matrix-${meta.id}";};

# In the matrix service
idr.continuwuity.ha = {user = "matrix-${meta.id}"; client = "matrix"; image = "rbd/matrix";};
services.storage = {
  imports = [ceph.idr.ceph.clients.matrix.module];
  idr.mesh.id = meta.storageId;
};
```

When moving from local storage, stop the homeserver and copy its whole
data directory to `data/` on the image, owned by `matrix-<role-id>`, before
starting any candidate. Only the owner mounts the image. The mount uses
synchronous writes, so storage latency affects sends and uploads. Continuwuity
waits for the complete media file to be written before acknowledging an upload.

After a host crash, recovery takes time for the mesh lease to expire,
the standby to acquire the image lock and the homeserver to open its
database. The new owner has 300 seconds by default to become ready,
allowing 180 seconds for RBD attachment and 120 for startup, migrations
and health checks. The same timeout applies if a running owner loses
readiness. The owner yields to another candidate if the timeout expires.
Before long migrations, increase `idr.mesh.singleton.healthTimeoutSeconds`
in the `matrix` service to cover the whole startup and adjust
`systemd.service.serviceConfig.TimeoutStartSec` for the homeserver itself.

Enable the same role on another machine to add or replace a candidate.
Drain an old candidate with `systemctl stop idr-mesh-netns@matrix-<role-id>.service`
before disabling its role. Keep the image. Stop all candidates before a
schema upgrade that older binaries cannot open.

Back up the whole data directory with writes and takeover stopped.
Restore the database, signing identity and media together. The example
uses `/var/lib/private/continuwuity-matrix-<role-id>` on local storage and
`/srv/continuwuity-matrix-<role-id>/data` on RBD. [Backups](https://continuwuity.org/maintenance#backups)

For `database_backup_path` or `unix_socket_path` outside the managed data
and runtime directories, give the service user write access to the
directory and add it to `systemd.service.serviceConfig.ReadWritePaths`.
Allow the reverse proxy to traverse the directory and connect to the socket.

With [telemetry](../telemetry/README.md), the collector receives OTLP
metrics. Check the Continuwuity dashboard for send latency, worker load,
pending deliveries and federation failures. Log alerts flag repeated OIDC
discovery failures and rejected LiveKit webhooks. Set
`settings.global.allow_otlp = true` for traces. Keep `/_continuwuity/metrics`
private if you enable Prometheus scraping.

### One homeserver outside the mesh

Give the homeserver a [private namespace](../network/README.md#place-a-service)
and a persistent directory. A client or bridge in the same namespace
can connect to `http://[::1]:8008`.

```nix
# In the matrix role on a machine with /persist, in place of the matrix service above
idr.network.namespaces."matrix-${meta.id}" = {};
system.services."matrix-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.continuwuity];
  idr.network.join = "matrix-${meta.id}";
  idr.dataDirs.default = {path = "/persist/matrix-${meta.id}"; requiredMount = "/persist";};
  idr.continuwuity.settings.global.server_name = "example.com";
};
```
