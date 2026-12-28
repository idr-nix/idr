## Telegram bridge for Matrix

Run the Go version of [mautrix-telegram](https://docs.mau.fi/bridges/go/telegram/)
as a Matrix application service. The homeserver sends room events to the
bridge, and the bridge uses the homeserver's client API. One bridge can
serve many Telegram accounts.

### Bridge role

Register a [Telegram application](https://core.telegram.org/api/obtaining_api_id).
Replace `12345678` with its numeric ID and put its API hash in SOPS.
IDR [generates](../secrets/README.md#generate-a-sops-value) both application
service tokens and the bridge's encryption key once. Each side accepts
one token per direction, so keep `rotate = null`. The Matrix and bridge machines need
the registration file and their shared mesh PSK. Keep the API hash and
encryption key on the bridge machines.

This role allows Alice to link her Telegram account. Use the Matrix
server name from her user ID for `homeserver.domain`. The example uses
`matrixId`, `telegramId` and `edgeId` for the three services' mesh IDs.

```nix
# In the bridge role, config is the machine configuration.
system.services = {
  telegram = {config, ...}: {
    imports = [
      top.inputs.idr.modules.service.mautrix-telegram
      top.inputs.idr.modules.service.envoy-gateways
    ];
    idr.mesh.id = telegramId;
    idr.mesh.peers.${matrixId} = {
      psk = {sopsFile = ./matrix-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      inbound.appservice = {
        proto = "tcp";
        inherit (config.idr.mautrix-telegram.settings.appservice) port;
      };
    };
    idr.mautrix-telegram.settings = {
      homeserver = {
        domain = "example.org";
        address = "http://${matrixId}.mesh:8008";
      };
      appservice = {
        as_token = {sopsFile = ./registration.enc.json; key = "as_token"; generate.random.bytes = 32; rotate = null;};
        hs_token = {sopsFile = ./registration.enc.json; key = "hs_token"; generate.random.bytes = 32; rotate = null;};
      };
      network = {
        api_id = 12345678;
        api_hash = {sopsFile = ./telegram.enc.json; key = "api_hash";};
        proxy = {type = "socks5"; address = "127.0.0.1:1080";};
      };
      bridge.permissions."@alice:example.org" = "user";
      encryption = {
        allow = true;
        default = true;
        msc4190 = true;
        pickle_key = {sopsFile = ./telegram.enc.json; key = "pickle_key"; generate.random.bytes = 32; rotate = null;};
      };
    };
    idr.secrets.edge-psk = {sopsFile = ./edge-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
    idr.envoy.gateways.edge = {
      id = edgeId;
      psk = top.inputs.idr.lib.secretSourceOf config.idr.secrets.edge-psk;
      egress.listeners = [];
      egress.forwardProxy = {allowPublic = true; tls = false;};
    };
    systemd.service.after = ["telegram-socks.service"];
  };
  telegram-socks = {
    imports = [top.inputs.idr.modules.service.gost];
    idr.network.join = "telegram";
    idr.gost.upstream =
      config.system.services.telegram.idr.envoy.gateways.edge.egress.forwardProxy.url;
  };
};
```

[GOST](../gost/README.md) forwards Telegram's binary traffic through
[Envoy](../envoy/README.md#forward-proxy-for-runtime-destinations).
On the gateway, enable `idr.forwardProxy` and import
`telegram.idr.envoy.gateways.edge.module` from a bridge machine. The grant
allows public TCP destinations on port 443. Telegram supplies data center
addresses at runtime. Add other required ports to the grant's `ports`.
Leave `network.proxy_dcs` empty to proxy all data centers and bot login.

Use the bridge's [native settings](https://docs.mau.fi/configs/mautrix-telegram/latest)
under `settings`. IDR advertises the bridge's mesh name and
`appservice.port` (29317 by default). To use a different callback URL,
set `appservice.address`. The provisioning API is disabled by default.

The bridge decrypts messages in encrypted Matrix rooms
to forward them to Telegram. With delegated Matrix login, enable
[`encryption.msc4190`](https://docs.mau.fi/bridges/general/end-to-bridge-encryption.html#use-with-next-gen-auth-oauth-mas-msc4190).
Keep `pickle_key` with the database for its entire lifetime.

### Homeserver role

Import the mesh peer and use the bridge's generated registration.
Pass the homeserver machine's `pkgs` so it can render the tokens on
its own architecture. This example extends the
[Continuwuity role](../continuwuity/README.md#bridges).

```nix
# In the Matrix role, pkgs comes from the NixOS module arguments.
system.services.matrix = {config, ...}: let
  telegram = top.self.nixosConfigurations.telegram-1.config.system.services.telegram;
  bridge = telegram.idr.mautrix-telegram;
in {
  imports = [telegram.idr.mesh.peers.${matrixId}.module];
  idr.mesh.peers.${telegramId}.inbound.matrix = {proto = "tcp"; port = 8008;};
  idr.secrets.telegram = bridge.registration pkgs;
  idr.continuwuity.settings.global.appservice_registration_files.${bridge.settings.appservice.id} =
    config.idr.secrets.telegram;
};
```

If the homeserver uses an outgoing proxy, exclude `${telegramId}.mesh`
as in the [federation example](../continuwuity/README.md#federation).
Other homeservers can load the same registration as a runtime file.
Keep `appservice.id` (default `telegram`) and the `senderLocalpart` derived
from it stable. For a second bridge on the same server, give it a distinct
ID, `appservice.bot.username` and `appservice.username_template` so their
user namespaces stay separate.

Deploy both roles together when changing either token, the callback
address, user namespaces or encryption flags in the registration.
The bridge and homeserver accept one token in each direction. During the rollout,
requests can fail until both sides have switched. Continuwuity keeps
pending deliveries under the registration ID. After a pause, a new message
can trigger delivery of queued events.

### On one machine without the mesh

Omit the mesh IDs, peer grants and Envoy gateway declarations. Put the
bridge and [homeserver](../continuwuity/README.md#one-homeserver-outside-the-mesh)
in the same private namespace. Keep the tokens and registration above,
taking `telegram` from the local machine.

```nix
# In the role on a machine with /persist, alongside the other bridge settings
system.services = {
  telegram = {
    idr.network.join = "matrix";
    idr.dataDirs.default = {path = "/persist/telegram"; requiredMount = "/persist";};
    idr.mautrix-telegram.settings.homeserver.address = "http://[::1]:8008";
  };
  telegram-socks = {
    idr.network.join = "matrix";
    idr.gost.upstream = "http://egress.internal:3128";
  };
};
```

The default callback is `http://[::1]:29317`. Give the SOCKS adapter
the URL of an HTTP CONNECT gateway reachable from `matrix`.

### Connect an account

From the homeserver, check for HTTP 200 on
`/_matrix/mau/ready` at the bridge's callback URL. Open a private
chat with `@telegrambot:example.org` and send `help`.
Send `login qr` and scan the code in Telegram under **Settings → Devices →
Link Desktop Device**. Follow the bot's prompts to finish
[signing in](https://docs.mau.fi/bridges/go/telegram/authentication.html).
Each authorized Matrix user signs in separately.

### Storage and takeover

The default SQLite database holds Telegram sessions, room mappings and
Matrix encryption state. Stop the bridge before backing up its whole
state directory. For automatic takeover, use one
[mesh singleton](../mesh/README.md#a-single-active-instance) with an
exclusive [Ceph RBD image](../ceph/README.md).

```nix
# In the bridge role, ceph is the storage service configuration.
users.groups.telegram.gid = 15104;
users.users.telegram = {isSystemUser = true; uid = 15104; group = "telegram";};
system.services.telegram = {
  idr.mautrix-telegram.ha = {
    user = "telegram";
    client = "telegram";
    image = "rbd/telegram";
  };
  services.storage = {
    imports = [ceph.idr.ceph.clients.telegram.module];
    idr.mesh.id = storageId;
  };
};
```

Enable the same role on each candidate with the same mesh IDs, UID, GID,
image and secrets. Only the owner opens the database. The local SOCKS5
adapter follows the owner. Allow time for the disk lock to transfer and
the bridge to reconnect. To retire a candidate, stop
`idr-mesh-netns@telegram.service` on it before removing the role.
Keep the image and keys when replacing a machine. To move an existing
bridge to RBD, stop it and copy the contents of
`/var/lib/private/mautrix-telegram-telegram/` to `data/` on the image,
owned by `telegram`, before starting the candidates.

For [PostgreSQL](../postgresql/README.md#a-database-for-an-application),
give the bridge its own database. With IDR's PostgreSQL client, use its
local endpoint and enable the singleton directly for takeover.

```nix
# In the bridge role, db is the PostgreSQL service configuration.
system.services.telegram = {config, ...}: {
  imports = [db.idr.postgresql.clients.telegram.module];
  idr.mesh.singleton.enable = true;
  idr.mautrix-telegram.settings.database = {
    type = "postgres";
    uri = "${config.idr.postgresql-client.telegram.url}?sslmode=disable";
  };
};
```

For a server that requires a password, include the username in `uri`
and supply the password as a runtime secret in
`idr.mautrix-telegram.databasePassword`.

With [monitoring](../telemetry/README.md), alerts cover failed startup
and recurring connection problems with the homeserver or Telegram.
Keep `logging.min_level` at `info` for normal operation. Debug logs can
include message text.
