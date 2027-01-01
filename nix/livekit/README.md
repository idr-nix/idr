## LiveKit

Run [LiveKit](https://docs.livekit.io/transport/self-hosting/) on the
[mesh](../mesh/README.md) to host WebRTC rooms. Use
[replicas](#replicas) for high availability. Applications use its API
and can sign room tokens. Give a signing secret only to a service trusted
to grant any LiveKit permission.

### Server

This role runs one server and admits an application called `studio`.
Keep each client's API secret and WireGuard preshared key (PSK) in a
file of their own. Both the server's machines and the client's read it.
The roles declare their services' mesh IDs in their
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/media/flake-module.nix
idr.meta.roles.media.mediaId = "1e1e1e1e1e1e";

# nix/role/studio/flake-module.nix
idr.meta.roles.studio.studioId = "5d5d5d5d5d5d";
```

```nix
# nix/role/media/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.media;
  cfg = config.idr.roles.${meta.name};
  sopsFile = ./studio.enc.json;
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "LiveKit";
  config = lib.mkIf cfg.enable {
    system.services."media-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.livekit];
      idr.mesh.id = meta.mediaId;
      idr.livekit = {
        settings = {
          port = 7880;
          rtc.udp_port = 7882;
          rtc.tcp_port = 7881;
          room.empty_timeout = 300;
        };
        clients.studio = {
          meshId = top.self.idr.meta.roles.studio.studioId;
          psk = {inherit sopsFile; key = "psk"; generate.wireguard.psk = true;};
          apiSecret = {inherit sopsFile; key = "api-secret"; generate.random.bytes = 32;};
        };
      };
    };
  };
}
```

Set `idr.roles.${top.self.idr.meta.roles.media.name}.enable = true;` on the
media machine. Use LiveKit's
[own settings](https://github.com/livekit/livekit/blob/v1.14.1/config-sample.yaml).
Give a [secret](../secrets/README.md#secrets-in-module-options) in place
of a password, a signing secret or the name of a file holding a secret.
IDR writes the settings when the service starts.

For [Ingress](../livekit-ingress/README.md) and [Egress](../livekit-egress/README.md)
leave `psrpc.IngressInternal.StartIngress` and
`psrpc.EgressInternal.StartEgress` at their `logging.component_levels`
default of `"error"` to keep signed URLs and stream keys out of timeout
warnings. For web sources and custom room templates, check the API
metrics for request latency and status.

To manage API keys yourself, give the secret for each key ID in
`settings.keys`. With only external keys you can also supply the whole
file in `settings.key_file`.

### Applications

Import the client module from any server in the cluster. Here the
application reads `credentials` under `$CREDENTIALS_DIRECTORY` at startup.

```nix
# nix/role/studio/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.studio;
  cfg = config.idr.roles.${meta.name};
  media = top.self.nixosConfigurations.media-1.config.system.services."media-${top.self.idr.meta.roles.media.id}";
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the studio";
  config = lib.mkIf cfg.enable {
    system.services."studio-${meta.id}" = {config, ...}: let
      client = config.idr.livekit-client.studio;
    in {
      imports = [media.idr.livekit.clients.studio.module];
      idr.mesh.id = meta.studioId;
      process.argv = [(lib.getExe pkgs.studio)];
      idr.secrets-restarts = [client.credentials.restartTarget];
      systemd.service = {
        environment.LIVEKIT_URL = client.wsUrl;
        serviceConfig.LoadCredential = ["credentials:${client.credentials.path}"];
      };
    };
  };
}
```

`credentials` contains JSON with `version` (1), `api_key` and `api_secret`.
Read it once for a consistent pair. A module rendering an application's
settings can use `client.apiKey` and `client.apiSecret` as secret references.
`client.url` is the HTTP API, `client.wsUrl` the WebSocket endpoint.
`client.host` and `client.port` give their parts. Give each client imported
into one service a distinct name, including clients of different clusters.

### Signaling and media

The client module grants access to the server's API and signaling port
and the configured ICE ports. On the server, set
`idr.mesh.peers.<id>.inbound.udp.enable = false` and likewise for `tcp`
and, with `rtc.use_stun_port_as_ice`, `stun`, to admit a peer only to the
API and signaling. By default LiveKit advertises
the instance's mesh address and gathers ICE candidates on `idr-mesh`.
For more UDP ports, use a mux range such as
`rtc.udp_port = "7882-7885"` or set `rtc.port_range_start` and
`rtc.port_range_end`. Set `rtc.tcp_port = 0` to disable ICE/TCP.

For public clients, route HTTPS and WebSockets to the API port through
[Envoy ingress](../envoy/README.md#gateways). Enable
`upgrade_configs = [{upgrade_type = "websocket";}];` in its HTTP connection
manager and give long-lived signaling requests a route timeout of `"0s"`.
Relay their media through
[coturn](../coturn/README.md#configure-a-gateway) with `relay = "mesh"`
and the LiveKit service ID in `relayTo`. Give LiveKit the same REST secret
as the gateway. List each public TURN listener the clients can use.

```nix
# In the `let` of the media role
turn = top.self.nixosConfigurations.turn-1.config.system.services."turn-${top.self.idr.meta.roles.turn.id}";

# In the media service, written as {config, ...}: { ... }
imports = [
  top.inputs.idr.modules.service.livekit
  turn.idr.mesh.peers.${meta.mediaId}.module
];
idr.mesh.peers.${top.self.idr.meta.roles.turn.turnId}.inbound.media = {
  proto = "udp";
  port = config.idr.livekit.settings.rtc.udp_port;
};
idr.secrets.turn = turn.idr.secrets.rest;
idr.livekit.settings.rtc.turn_servers = [{
  host = "turn.example.com";
  port = 3478;
  protocol = "udp";
  secret_file = config.idr.secrets.turn;
}];
```

Without TURN or explicit `rtc.stun_servers`, LiveKit suggests public STUN
servers to participants. For direct public ICE, each room's media must
reach its host. Give each server its own reachable address and ports,
configure `rtc.node_ip`, and publish only those media ports. Set
`rtc.advertise_internal_ip` to keep the internal candidates too.

### Replicas

Use one shared Redis-compatible store per LiveKit cluster. LiveKit uses it
for rooms and messaging. Here the role imports a
[Valkey Sentinel client](../valkey/README.md#replicas-and-failover)
called `media`. Any Redis service supported by LiveKit works.

```nix
# In the `let` of the media role
database = top.self.nixosConfigurations.db1.config.system.services."database-${top.self.idr.meta.roles.database.id}";

# In the media service, written as
# {config, ...}: let db = config.idr.valkey-client.media; in { ... }
imports = [
  top.inputs.idr.modules.service.livekit
  database.idr.valkey.clients.media.module
];
idr.livekit = {
  replicas = {
    enable = true;
    count = 3;
    psk = {sopsFile = ./members.enc.json; key = "psk"; generate.wireguard.psk = true;};
  };
  settings.redis = {
    sentinel_master_name = db.sentinel.primaryName;
    sentinel_addresses = ["${db.host}:${toString db.sentinel.port}"];
    username = db.user;
    password = db.password;
  };
};
```

Enable the same role on three machines. Every instance can accept signaling.
A room's media stays on one instance. Allow enough capacity to lose one.
A failed host interrupts the rooms it carries. New rooms may have to wait
for the Redis message bus to reconnect after a failover. A server isolated from
Redis for five seconds can still carry media while a new join starts a
second copy of its room elsewhere. Participants in different copies cannot
hear one another. [Upstream issue](https://github.com/livekit/livekit/issues/5051).

[Rolling restarts](../mesh/README.md#health-checks-and-rolling-restarts)
withdraw one replica at a time. LiveKit drains its rooms before exiting.
After ten seconds of shutdown the deployment lets the restart continue
in the background.
Use `idr-mesh status` to check completion. A continuously occupied room can
hold up further restarts. Set `systemd.service.serviceConfig.TimeoutStopSec`
to bound that wait at the cost of disconnecting participants at the deadline.

To grow, enable the role on another machine. To retire a server, stop
its service and wait for it to drain, then disable the role. Replace a
server by adding one and retiring the old one. Keep `replicas.count` equal
to the number of server instances for managed key rotation. Preserve the
store and its credentials. The server's local media state lasts for the
life of its process.

### A single server outside the mesh

For a local deployment, join a [private namespace](../network/README.md)
and use LiveKit's own API keys. Leave out `idr.mesh.id` or keep the ID
and set `idr.mesh.enable = false`.

```nix
# In the media role, in place of the media service above
idr.network.namespaces."media-${meta.id}" = {};
system.services."media-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.livekit];
  idr.network.join = "media-${meta.id}";
  idr.livekit.settings.keys.studio = {sopsFile = ./studio.enc.json; key = "api-secret";};
};
```

An application in the same namespace connects to `ws://127.0.0.1:7880`
with the `studio` key and its signing secret. By default LiveKit advertises
the IPv6 address of `idr-local` for ICE. To rotate a key, add a second
key ID, deploy it on the server, then switch the applications. Remove the
old key when all tokens it signed have expired.

### Key rotation

Give each client at least 32 random bytes. Run
[`idr-rotate-keys --generated`](../../docs/key-rotation.md#generated-secrets)
to rotate due keys, then deploy all affected machines once in either order.
Each value has a distinct key ID. Servers accept the new and
[previous](../secrets/README.md#keep-the-previous-value-during-rotation)
values. Clients start using the new credential as soon as the cluster
confirms all expected servers accept it and the local secret is available.
Consumers of the selected file restart or reload through its secret targets.

The previous secret is kept for `idr.livekit.rotation.clientRetention`
on clients and `serverRetention` on servers. For generated secrets both
intervals begin at promotion in the checkout. For manual secrets the
clock starts at installation on each machine. The defaults are two and three days. Expiry on a server
schedules another restart. If an occupied service turn prevents a
credential restart, IDR retries it while the running service still has
the old credentials. Allow time for deployment skew, room drains,
and reconnects with tokens signed under the old key. Keep the same set
of machines through rotation. Finish one rotation before beginning
another, including a rollback.

### Webhooks

Use a dedicated signing key. Admit the LiveKit mesh peer to the
receiver's port. For an external endpoint, route its host and port through
[Envoy egress](../envoy/README.md#gateways).

```nix
# In the media service
idr.livekit.settings = {
  keys.events = {sopsFile = ./events.enc.json; key = "secret"; generate.random.bytes = 32; rotate = null;};
  webhook = {
    api_key = "events";
    urls = ["http://${top.self.idr.meta.roles.studio.studioId}.mesh:8080/livekit"];
  };
};
```

Have the receiver verify the signed events. To rotate, first deploy a
second key with a new ID on servers and receivers. Once all receivers
accept it, switch `webhook.api_key`. Remove the first key when all
signers have switched and pending deliveries have finished.

### Monitoring

With [telemetry](../telemetry/README.md), the collector scrapes LiveKit
on port 6789 by default. Set `settings.prometheus.port` to move it. A
password-protected endpoint needs a separate authenticated scraper.
The LiveKit dashboard shows room load, media quality, API latency,
capacity and deployment progress. Rotation alerts report keys still
waiting for activation after three hours. The estimate of remaining
overlap starts when a server sees the change. A generated key's retention
already started at promotion. Allow for that difference when responding
to an alert.
