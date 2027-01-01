## TURN and STUN gateways

A TURN gateway runs coturn on the [service mesh](../mesh/README.md) or in
[a private network namespace](#a-gateway-without-the-mesh). Clients
use STUN to discover their public address and TURN to allocate a relay.
Set `idr.coturn.relay` on each TURN gateway for the peers its clients reach.
For STUN alone, set `idr.coturn.settings.stun-only = true` and omit `relay`.

| Relay mode | Address returned to the client | Reachable peers |
|---|---|---|
| `"internet"` | Public address | Internet peers |
| `"mesh"` | Gateway's mesh IPv6 address | Services in `relayTo` |
| `"private"` | Assigned private address | Hosts or networks in `privatePeers` |
| `"local"` | Gateway's own IPv6 address | Other clients that hold a relay on the same instance |

Mesh and IPv6-only private relays default to IPv6 when clients omit the
address family. Give each relay mode its own gateway service and, on the
mesh, its own mesh ID.
Use different listening ports for gateways that publish listeners on the same
host.

### Configure a gateway

The `turn` role below relays to a mesh media server and accepts time-limited
credentials. Point `turn.example.com` in public DNS at the public address
of each gateway machine. In the `turn` role, declare a certificate for that
name. Generate the TURN REST secret and mesh preshared key (PSK) in
separate SOPS files. The gateway keeps overlapping keys for
[REST credentials](#rotate-a-rest-secret). The roles declare their services'
mesh IDs in their [metadata](../../docs/mk-role.md#role-metadata).
See [roles](../../docs/mk-role.md) and [certificates](../idr/certs/README.md#use-a-certificate).

Import `inputs.idr.modules.service.coturn` in the gateway service. For an
internet gateway, set `relay = "internet"`, omit `relayTo` and declare mesh
peers only for services that use the gateway over the mesh.

```nix
# nix/role/turn/flake-module.nix
idr.meta.roles.turn.turnId = "aaaaaaaaaaaa";

# nix/role/media/flake-module.nix
idr.meta.roles.media.mediaId = "1e1e1e1e1e1e";
```

```nix
# nix/role/turn/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.turn;
  cfg = config.idr.roles.${meta.name};
  media = top.self.idr.meta.roles.media;
  tlsKey = top.config.idr.secrets."tls-${meta.id}";
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name} = {
    enable = lib.mkEnableOption "the TURN gateway";
    realm = lib.mkOption {type = lib.types.str; default = "turn.example.com";};
    listeningPort = lib.mkOption {type = lib.types.port; default = 3478;};
  };

  config = lib.mkIf cfg.enable {
    system.services."turn-${meta.id}" = {config, ...}: {
      imports = [top.inputs.idr.modules.service.coturn];
      idr.mesh.id = meta.turnId;
      idr.mesh.peers.${media.mediaId}.psk = {sopsFile = ./media-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      idr.secrets.rest = {sopsFile = ./rest.enc.json; key = "rest"; generate.random.bytes = 32;};
      idr.secrets.chain.chainOf = tlsKey;

      idr.coturn = {
        relay = "mesh";
        relayTo = [media.mediaId];
        public.sources = top.idr-lib.allNetworks;
        settings = {
          realm = cfg.realm;
          listening-port = cfg.listeningPort;
          cert = config.idr.secrets.chain;
          pkey = tlsKey;
          use-auth-secret = true;
          no-tcp-relay = true;
        };
        database.maxCredentialLifetime = 86400;
        database.secrets.${cfg.realm} = [config.idr.secrets.rest];
      };
    };
  };
}
```

For each service in `relayTo`, declare its mesh ID and PSK in the gateway's
`idr.mesh.peers`. Leave the peer's `etcd` unset to use the gateway's cluster.
In the media role, import the gateway's peer module to share the PSK. Set
the media server's own `idr.mesh.peers.<gateway-id>.inbound` to the port or
range it listens on. One UDP port is enough if the server uses it for all
calls. Have it announce its mesh address and media port to clients in its
ICE candidates.

```nix
# nix/role/media/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.media;
  cfg = config.idr.roles.${meta.name};
  turn = top.self.idr.meta.roles.turn;
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name} = {
    enable = lib.mkEnableOption "the media server";
    mediaPort = lib.mkOption {type = lib.types.port; default = 50000;};
  };

  config = lib.mkIf cfg.enable {
    system.services."media-${meta.id}" = {
      imports = [
        top.self.nixosConfigurations.turn-1.config.system.services."turn-${turn.id}".idr.mesh.peers.${meta.mediaId}.module
      ];
      idr.mesh.id = meta.mediaId;
      idr.mesh.peers.${turn.turnId}.inbound.media = {proto = "udp"; port = cfg.mediaPort;};
      # Configure the media server here to listen on cfg.mediaPort.
    };
  };
}
```

```nix
# nix/machine/turn-1/configuration.nix, likewise any replicas
idr.roles.${top.self.idr.meta.roles.turn.name}.enable = true;

# nix/machine/media-1/configuration.nix
idr.roles.${top.self.idr.meta.roles.media.name}.enable = true;
```

### Private TURN over IPsec

To relay media to a customer server, assign the TURN gateway an address in
the server's IP family. Use the port rules from `turn`, the configured
private TURN service.
[Configure the IPsec gateway](../ipsec/README.md#configure-the-ipsec-gateway)

```nix
# nix/role/private-turn/flake-module.nix
idr.meta.roles.private-turn.privateTurnId = "777777777777";

# In the IPsec gateway's service
idr.ipsec.attachments.${top.self.idr.meta.roles.private-turn.privateTurnId} = {
  addresses = ["10.80.0.10"];
  inherit (turn.idr.coturn.ipsecRules) inbound outbound outboundLocal;
};
```

On the TURN machine, import the attachment from the configured IPsec
gateway service, `ipsec`. Use customer networks reachable through the attachment in
`privatePeers`.

```nix
# In the private-turn role
system.services."private-turn-${meta.id}" = {config, ...}: {
  imports = [
    top.inputs.idr.modules.service.coturn
    ipsec.idr.ipsec.attachments.${meta.privateTurnId}.module
  ];
  idr.secrets.rest = {sopsFile = ./turn-rest.enc.json; key = "rest"; generate.random.bytes = 32; rotate = null;};
  idr.coturn = {
    relay = "private";
    privateAddresses = config.idr.ipsecAttachment.addresses;
    privatePeers = ["10.81.2.0/24"];
    settings = {
      realm = "turn.customer.example";
      use-auth-secret = true;
      static-auth-secret = config.idr.secrets.rest;
      no-tcp-relay = true;
    };
  };
};
```

Private addresses enable private listeners by default. Give customer clients
a TURN URI such as `turn:10.80.0.10:3478` or use a DNS name for that address.
Set `privateListeners = false` to turn off the private listeners.

Every realm may relay to all of `privatePeers` by default. To give each
realm its own peers among them, set `settings.allowed-peer-ip = []` and
list the realm's peers in `database.allowedPeerIps.<realm>`.

To connect private clients to a mesh media server, keep the private listener,
set `relay = "mesh"` and list the server in `relayTo`. Permit the gateway on
the server's mesh media ports. An IPv4 client can then receive an IPv6 relay
candidate for that server. [Mesh relay setup](#configure-a-gateway)

An IPsec rekey preserves running allocations. A tunnel outage interrupts
media until routing returns. After an allocation expires or the TURN machine
fails, the client must allocate again and renegotiate its ICE candidate.

### A gateway without the mesh

For STUN or a local or private TURN relay, omit `idr.mesh.id` and join a
private network namespace. To keep a configured ID outside the mesh, set
`idr.mesh.enable = false`. With `relay = "local"`, two clients that each
allocate a relay exchange the addresses and reach each other through the
gateway, and nothing else. The [connectivity server](../connectivity/server/README.md)
runs one like this beside NATS.

```nix
# nix/role/turn/nixos-module.nix, in place of the turn service above
idr.network.namespaces."turn-${meta.id}" = {};
system.services."turn-${meta.id}" = {config, ...}: {
  imports = [top.inputs.idr.modules.service.coturn];
  idr.network.join = "turn-${meta.id}";
  idr.secrets.alice = {sopsFile = ./turn.enc.json; key = "alice";};
  idr.coturn = {
    relay = "local";
    public.sources = top.idr-lib.allNetworks;
    settings = {
      realm = "turn.example.com";
      lt-cred-mech = true;
      no-tcp-relay = true;
    };
    database.users."turn.example.com".alice = config.idr.secrets.alice;
  };
};
```

### Applications and credentials

In the role that issues TURN credentials, reference the gateway's REST secret
source. This makes the application's machine a recipient of the same SOPS
file and gives the service the same key.

```nix
# nix/role/app/nixos-module.nix, in the app service
idr.secrets.rest =
  top.self.nixosConfigurations.turn-1.config.system.services."turn-${top.self.idr.meta.roles.turn.id}".idr.secrets.rest;
```

Read the secret at `config.idr.secrets.rest.path`. With the default
separator, the username is `<expiry>:<user-id>`, with expiry in Unix
seconds. For the password, compute HMAC-SHA1 over the whole username
using the REST secret as the key, then Base64-encode the result. Clients
need an unexpired credential to start a session and can refresh an
existing allocation after expiry.

Give clients the username, password and URIs for the listeners they use.

| Service | URI |
|---|---|
| STUN | `stun:turn.example.com:3478` |
| TURN over UDP | `turn:turn.example.com:3478?transport=udp` |
| TURN over TCP | `turn:turn.example.com:3478?transport=tcp` |
| TURN over TLS | `turns:turn.example.com:5349?transport=tcp` |

Set `settings.realm` for either authentication method. A nonempty
`settings.user` enables long-term passwords (`lt-cred-mech`). A nonempty
`settings.static-auth-secret` enables time-limited credentials
(`use-auth-secret`). Use separate gateways if you offer both.

If you use a database or the list of credentials can become empty, set
the corresponding flag to `true` in `settings`. Authentication stays
enabled even when no credentials remain. To allow anonymous TURN, set
`settings.no-auth = true`.

On the example gateway, any valid credential grants access to the media ports
of every service in `relayTo`. Use separate gateways for different sets of peers.

### Listeners and relay ports

| Under `idr.coturn.settings` | Default ports | Who can reach them |
|---|---|---|
| `listening-port` | 3478, UDP and TCP | Mesh peers at `<gateway-id>.mesh` and clients on enabled public or private listeners. |
| `tls-listening-port` | 5349, TLS over TCP and optional DTLS over UDP | The same clients, when both `cert` and `pkey` are set. Set `dtls = true` to enable DTLS. |
| `min-port`, `max-port` | 20000–29999, UDP and TCP | Peers allowed by the [relay mode](#turn-and-stun-gateways). |

Set `idr.coturn.public.sources` to the client networks or `top.idr-lib.allNetworks`
to enable public listeners, even on a gateway with private addresses.
The list defaults to empty. Set `idr.coturn.public.enable = false` to
disable public listeners while keeping an imported source list.

Keep at least one listener enabled and
choose listening ports outside the relay range of the same transport. With
`no-tcp-relay = true`, the gateway opens only UDP relay ports, and with
`no-udp-relay = true` only TCP ones. Clients can still allocate a UDP relay
through a TCP or TLS listener.

With `relay = "internet"`, IDR publishes the relay range to all networks
by default, even when only mesh clients can allocate a relay. The client
list in `public.sources` applies only to the listening ports. To restrict
incoming traffic to the relay ports, replace the example prefix below
with the public networks of your peers for each enabled transport.

```nix
# nix/role/turn/nixos-module.nix, in the turn service
idr.network.links.physical.publish = {
  coturn-relay-udp.sources = ["192.0.2.0/24"];
  coturn-relay-tcp.sources = ["192.0.2.0/24"];
};
```

Each allocation uses a relay port, so an instance holds at most 10000
allocations at once by default. Widen the range or add instances for more
capacity. A SIP gateway uses the same default range for `idr.sip.gateway.mediaPorts`.
On a machine running both SIP and an internet TURN gateway, give them different
ranges. Evaluation rejects overlapping published ranges for the same protocol.
A mesh or local TURN gateway can share the SIP range because it leaves its
relay ports unpublished.

Public listeners and internet relays need a public host address and a
workload publish-link address of the same family. Internet relays advertise
the first address of each family in `idr.mesh.publicAddresses`, or the first
the mesh discovers. Use the address the host sends from in each family.
See [published ports](../network/README.md#publish-ports).

An internet relay sends to each call's peer, which may be at any address
and port. The gateway can therefore send UDP to ports 1024–65535 anywhere,
and TCP when TCP relays are enabled. This outbound permission opens no
inbound ports. Coturn blocks private and other special-purpose ranges by
default. A plain assignment to `idr.coturn.settings.denied-peer-ip` replaces
all these ranges. To block an additional address while keeping them, set
`idr.coturn.settings.denied-peer-ip = lib.mkDefault [address]`.

A mesh gateway with public listeners gets the same outbound UDP access to
reach clients after an idle flow expires. With mesh relays and mesh-only
listeners, the gateway needs no internet access.

### Coturn settings

Write `turnserver.conf` options under `idr.coturn.settings`. A flag takes
`true` to enable it or `false` to omit it. Give a string or integer for a
value and a list for a repeated option. Use literal ports and booleans for
settings that determine which ports open.

For a static REST secret, keep the source in the TURN role and replace
its `database.secrets` entry with a setting that takes the secret reference.

```nix
# nix/role/turn/nixos-module.nix, in the turn service, in place of its rest secret
idr.secrets.rest = {sopsFile = ./rest.enc.json; key = "rest"; generate.random.bytes = 32; rotate = null;};
idr.coturn.settings.static-auth-secret = config.idr.secrets.rest;
```

When the gateway starts coturn, it writes the secret's content into coturn's
private configuration. The secret never enters the Nix store. File settings
(`cert`, `pkey`, `dh-file` and `CA-file`) take only secrets and receive the
path of the gateway's private copy. Text values, including secrets used as
text, must fit on one line and must not end with a semicolon.

When an application such as ACME renews a
[file of the machine](../secrets/README.md#use-a-file-of-the-machine),
the gateway updates the copy and coturn rereads it while serving allocations.

```nix
# nix/role/turn/nixos-module.nix, in the turn service, in place of its cert and pkey
idr.secrets = {
  turn-cert = {path = "/var/lib/acme/turn.example.com/fullchain.pem"; group = "turn-tls-${meta.id}";};
  turn-key = {path = "/var/lib/acme/turn.example.com/key.pem"; group = "turn-tls-${meta.id}";};
};
idr.coturn.settings = {
  cert = config.idr.secrets.turn-cert;
  pkey = config.idr.secrets.turn-key;
};
```

Give the certificate that group in the role's NixOS configuration:

```nix
# In config of nix/role/turn/nixos-module.nix
users.groups."turn-tls-${meta.id}" = {};
security.acme.certs."turn.example.com".group = "turn-tls-${meta.id}";
```

The gateway exports coturn's metrics from every generation through its
metrics file. You can set `prometheus-username-labels` to include usernames.
Set it only for long-term users: coturn keeps a series for every username,
and each REST credential has a new one.

### User database

`idr.coturn.database` manages a local SQLite database on each gateway machine.
With `use-auth-secret`, list the accepted REST secret references in
`secrets.<realm>`. For long-term users, set `users.<realm>.<name>` to the
password reference. A user whose password file is empty has no access.
Use `realmOptions` for per-realm bandwidth and quotas,
`allowedPeerIps` and `deniedPeerIps` for peer ranges, and `origins` to map
origins to realms. For third-party tokens, set `oauthKeys` and enable both
`oauth` and `lt-cred-mech` in `settings`.

For a separately managed database, leave `database = null` and set the
connection in `settings`. For PostgreSQL, give the password in
`userdbPassword`, which the gateway adds to the connection string. The
gateway reaches the database only as a [mesh peer](../mesh/README.md):
declare the database's service, here `postgres`, under the host name of the
connection string, and let that service accept the gateway on its port.

```nix
# nix/role/turn/nixos-module.nix, in the turn service
idr.coturn = {
  settings.psql-userdb = "host=postgres.internal.example.com dbname=coturn user=coturn sslmode=verify-full sslrootcert=system";
  userdbPassword = {sopsFile = ./turn.enc.json; key = "postgres";};
};
idr.mesh.peers.${top.self.idr.meta.roles.postgres.postgresId} = {
  psk = {sopsFile = ./turn.enc.json; key = "postgres-psk";};
  names = ["postgres.internal.example.com"];
};
```

For another backend, give the whole connection string as a secret
reference.

#### Rotate a REST secret

For a rotating `generate.random` or `generate.password` entry in
`database.secrets`, every gateway accepts the [next key](../secrets/README.md#prepare-the-next-value)
in advance. Deploy this configuration on all gateways before promoting
a key. Run `idr-rotate-keys --generated` and deploy the gateways and
issuers in any order within 24 hours.

Set `database.maxCredentialLifetime` to the longest credential lifetime
any issuer uses, in seconds. It defaults to a day. The previous key
remains valid for that duration plus two days for the rollout and clock
margin. Issuers still choose the expiry of each credential.

Keep `rotate = null` for a manually coordinated change.

1. Deploy both the old and new references in `database.secrets.<realm>`
   on every gateway instance.
2. Once every instance accepts both, switch the applications that issue
   credentials to the new secret.
3. Remove the old reference once the last credential signed with it has expired.

With `settings.static-auth-secret`, use a list of both references during
the overlap. Adding or removing a static secret starts a new generation.

### Deployments

Changing the coturn package or its startup configuration starts a new
coturn process, called a generation. This includes changes to text
secrets and advertised relay addresses. The deployment waits for the
replacement to serve new clients. If it fails to start, the deployment
fails and the current generation keeps serving.

Existing allocations stay with the old generation while it drains.
Renewing a certificate at the same path or updating the contents of the
declared database takes effect in all running generations without a replacement.

| Under `idr.coturn` | Default | How it affects a deployment |
|---|---|---|
| `slots` | 8 | Maximum concurrent generations, at least 2. If a replacement needs a slot and all are full, the oldest draining generation stops with its allocations. |
| `slotPorts.from` | 61000 | First internal port. Allow eight consecutive ports per slot, ending by 65535 and clear of listener and relay ports. When moving the range, leave room for generations still using the old ports. |
| `drainLimit` | `null` | By default a generation drains until its allocations end. Set a positive number of seconds to stop it after that time, ending any remaining allocations. |

Each generation counts `user-quota` and `total-quota` separately. During a
drain, TURN mobility (a change of client address or port) and new TCP relay
data connections can fail for an old allocation. Redeeming an old
generation's even-port `RESERVATION-TOKEN` from a new client address or
port can also fail.

Removing listener or relay ports can interrupt calls that use them.
Stopping the service, restarting its mesh namespace or rebooting ends all
allocations on that instance.

### Monitoring

On the gateway machine, `/run/idr-coturn-<unit>/status.json` shows the
addresses, each generation's state and allocation count, and any problem
applying the configuration. A `null` allocation count means unavailable.

The same directory holds `metrics.prom`. On a machine with a
[telemetry collector](../telemetry/README.md), these are metrics of the
service's source. Every series has a `gateway` label with the unit's name.
Coturn's own series also have `slot` and `state` labels.
For relay capacity, sum `turn_total_allocations` across generations on each
instance and compare it with the size of its relay range.

| Metric | What it shows |
|---|---|
| `idr_coturn_generations` | Generations by `state` (`current`, `draining`, `stopping`). |
| `idr_coturn_slots_free` | Slots available for new generations. |
| `idr_coturn_oldest_drain_seconds` | Age of the oldest drain, or 0. |
| `idr_coturn_forced_stops_total` | Draining generations stopped to free a slot. |
| `idr_coturn_start_failures_total` | Failed attempts to start a replacement or switch traffic to it. |
| `idr_coturn_problem` | 1 while the gateway cannot apply the requested configuration. |
| `idr_coturn_database_applied_timestamp_seconds` | Unix time of the last database update, or 0. |
| `idr_coturn_status_timestamp_seconds` | Unix time when the metrics file was written. |
