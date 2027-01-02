## Machine connectivity

Use `idr.connectivity` when a machine can move, has no stable public
address, or needs a fallback for blocked UDP ports. A single daemon finds
paths for the [service mesh](../mesh/README.md), the
[members of host etcd](../etcd/README.md#cluster-members) and
[their clients](../etcd/admission/README.md). On a LAN you can start
with just the machines themselves. No external service is configured by
default.

### One member and two clients

Alpha hosts etcd. Beta and Gamma each get a client group. Keep
the member's private key and root password in a file only Alpha can
read. The [member](../etcd/admission/README.md) exports the public part of
its generated WireGuard identity. Give each group its own SOPS file.

```nix
# nix/role/etcd/nixos-module.nix, enabled on Alpha
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.etcd;
  cfg = config.idr.roles.${meta.name};
  machines = top.self.nixosConfigurations;
  member = config.system.services."etcd-main-${meta.id}".idr.etcd;
in {
  # ... generated role declarations
  imports = with top.inputs.idr.modules.nixos; [etcd mesh];

  config = lib.mkIf cfg.enable {
    idr.connectivity.lan.advertise = true;
    idr.network.wireguardMTU.enable = true;
    disko.devices.zpool.p1.datasets."etcd-main-${meta.id}".type = "zfs_fs";
    system.services."etcd-main-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.etcd];
      idr.dataDirs.default = {path = "/p1/etcd-main-${meta.id}"; requiredMount = true;};
      idr.etcd = {
        mode = "host";
        cluster = "main";
        name = "alpha";
        clusterToken = "example-main";
        clientNetwork.privateKey = {
          sopsFile = ./member.enc.json;
          key = "private";
          generate.wireguard = {};
          rotate = null;
        };
        clients.beta.psk = {sopsFile = ./beta.enc.json; key = "psk"; generate.wireguard.psk = true;};
        clients.gamma.psk = {sopsFile = ./gamma.enc.json; key = "psk"; generate.wireguard.psk = true;};
      };
    };
    idr.etcd.clusters.main.rbac = lib.mkMerge [
      {rootPassword = {sopsFile = ./member.enc.json; key = "root"; generate.password = {}; rotate = null;};}
      (top.idr-lib.meshRbac "main" machines)
    ];
    idr.mesh = {
      enable = true;
      etcd.main = {
        ipv6Prefix = "fddf:31c2:9a73";
        endpoints.alpha = member.localEndpoint;
        username = "alpha-mesh";
        password = {sopsFile = ./alpha.enc.json; key = "mesh"; generate.password = {}; rotate = null;};
      };
    };
  };
}
```

Use a native ZFS dataset on the existing pool, as above, or a
[persistent data directory](../etcd/README.md#single-member) on another
filesystem. Enter the project's development shell to create Alpha's
[LAN signing key](lan/README.md). Commit the encrypted changes.

```nix
# Beta
top: {...}: let
  host = top.self.nixosConfigurations.alpha.config;
  member = host.system.services."etcd-main-${top.self.idr.meta.roles.etcd.id}".idr.etcd;
in {
  imports = [top.inputs.idr.modules.nixos.mesh];
  idr.network.wireguardMTU.enable = true;
  idr.mesh = {
    enable = true;
    etcd.main = {
      ipv6Prefix = "fddf:31c2:9a73";
      endpoints.alpha = member.clients.beta.endpoint;
      username = "beta-mesh";
      password = {sopsFile = ./beta.enc.json; key = "mesh"; generate.password = {}; rotate = null;};
    };
  };
}
```

On Gamma use `member.clients.gamma.endpoint`, its own mesh username
and its own password file. Give each mesh its own random IPv6 prefix.
Use the same prefix on all three machines.

The endpoint carries Alpha's discovery key, WireGuard public key,
addresses, ports and the **source** of the group's secret. For a member in
another project, take its configuration through that project's flake input.
Each machine provisions its own copy of the secret at runtime. Several
installations can take the same endpoint. Each generates its own key and
registers independently.

The private [gRPC proxy](../etcd/etcd-proxy/README.md) on Beta reaches
the member through WireGuard. Alpha's own proxy uses a local link.
The mesh agent uses its etcd account through that proxy. Declare workloads
and their peers as usual. Authorized peers can now talk directly, including
Beta and Gamma when Alpha is unavailable. Changes to mesh membership
still need etcd.

### Between networks

For a known address, set `idr.connectivity.publicAddresses` on Alpha
or `idr.etcd.clientNetwork.addresses` on the member. Either can list both
IPv4 and IPv6 literals. Clients learn these addresses through the exported
endpoint. Allow the configured UDP ports on upstream firewalls. The defaults
are 61009 for connectivity, 61011 and 61012 for the member's clients and
30000–32767 for the mesh. The member's HTTP port stays private.

When neither machine can be reached, use the [Mainline DHT](#find-a-peer-through-the-mainline-dht)
or give each machine the endpoint of a [connectivity server you run](server/README.md).
They can use different groups on the same server. These settings also
work for a machine using only the mesh. A remote host etcd endpoint
enables connectivity itself.

```nix
# Beta, for an optional server on a machine called public
top: {...}: let
  server = top.self.nixosConfigurations.public.config.system.services."connectivity-${top.self.idr.meta.roles.connectivity.id}";
in {
  imports = [top.inputs.idr.modules.nixos.connectivity];
  idr.connectivity = {
    enable = true;
    server = server.idr.connectivity.clients.beta.endpoint;
    portMapping.enable = true;
  };
}
```

The `server` setting supplies a STUN entry named `default` and, when the
group has the corresponding passwords, TURN and NATS entries of the same
name. Leave it unset to choose all three independently. Port mapping
works independently of the server. Enable it on networks where you want
to request and renew a mapping for the shared UDP port using PCP, NAT-PMP
or UPnP.

For separate servers or backups, give each endpoint a name. This role
uses a public STUN server and two IDR servers. A machine can override a
single setting such as `idr.connectivity.stun.public.enable = false`.

```nix
# Beta
top: {...}: let
  endpoints = name: let
    server = top.self.nixosConfigurations.${name}.config.system.services."connectivity-${top.self.idr.meta.roles.connectivity.id}";
  in server.idr.connectivity.clients.beta.endpoints;
  east = endpoints "public-east";
  west = endpoints "public-west";
in {
  imports = [top.inputs.idr.modules.nixos.connectivity];
  idr.connectivity = {
    enable = true;
    stun.public = {domain = "stun.example.org"; port = 3478; priority = 10;};
    stun.east = east.stun;
    turn.east = east.turn // {priority = 10;};
    turn.west = west.turn;
    turn.hosted = {
      priority = 200;
      domain = "turn.example.org";
      realm = "example.org";
      username = "beta";
      password = {sopsFile = ./beta.enc.json; key = "turn";};
    };
    nats.east = east.nats // {priority = 10;};
    nats.west = west.nats;
  };
}
```

IDR tries each protocol's endpoints one at a time, lowest `priority` first,
then by name on the first pass. The default priority is 100. It stays with a working
endpoint. Each IDR server exports its ports and `caFile`. For TURN and
NATS it also exports the `group`, `password` source and `retainFor`.

STUN searches separately for IPv4 and IPv6. Set `tlsPort` to try DTLS
if UDP fails. IDR keeps the first public mapping, or the first private
one if there is no public one. If a peer remains visible but punching
fails, IDR can ask other STUN servers during the first two minutes of
the outage and temporarily advertise a second public mapping alongside
the first. A public STUN server sees
the machine's public address and port. To introduce the machines, use
NATS, the DHT or an existing mesh connection to etcd.

Use the same order on both machines. Each keeps one NATS connection.
Independent brokers can introduce the machines only if both connect to
the same one. Use brokers that route the same subjects to each other
when one machine might lose access to a broker on its own. Both machines
also need a common TURN server for relayed traffic. If a peer remains
visible through NATS, the DHT or the mesh but the relay path fails, IDR
can try another server. It keeps a working relay while any peer uses it.

Peers advertise which TURN server they reached. After a failed path,
IDR can retry sooner and break a priority tie in favour of that server.
It matches the realm and ports, so the local names can differ. Older
peers work in either deployment order. Without an unambiguous match,
IDR uses the ordinary retry order.

For a TURN provider with a fixed login, set `username` in place of
`group`. Set `realm` if it differs from the domain on the certificate.
IDR requests an IPv6 relay first and can use an IPv4 relay over either
IPv4 or IPv6. IDR does not fetch short-lived credentials from a provider.

### Find a peer through the Mainline DHT

Two machines behind NAT can find each other before either can reach
etcd, without running a public server or opening an account. Add this
role to **both** machines. Keep the host member and client declarations
above, or the UDP service grants below. For the simplest setup, give
each caller its own group with a random PSK.

```nix
top: {...}: {
  imports = [top.inputs.idr.modules.nixos.connectivity];
  idr.connectivity = {
    enable = true;
    stun.public.domain = "stun.cloudflare.com";
    dht.enable = true;
  };
}
```

Enabling the DHT opts into the public BitTorrent network. Its nodes see
the source IP and can correlate lookups. IDR encrypts and signs the
addresses with keys derived from the group secret. During rotation it
also uses the retained PSK. Keep the clocks on both machines synchronized.
IDR ignores records older than five minutes and checks the actual path
before forwarding traffic. It gives existing discovery methods a head
start and stops DHT queries once all expected peers are connected.

The default starting node is `dht.libtorrent.org:25401`. To replace it,
set `idr.connectivity.dht.bootstrap.router = {domain = "dht.example.org"; port = 6881;};`
in the same role. Additional named nodes take `priority` and `enable`
like the STUN servers. IDR makes outbound UDP requests and serves no
DHT queries. The DHT exchanges addresses only. Keep TURN for networks
where punching fails. Where UDP is blocked altogether, use NATS and TURN
over TLS.

When several installations use the same grant, each needs a separate
name to publish its address. For example, set
`idr.connectivity.publish.tunnel.dhtClients = {laptop = true; tablet = true;};`
on the listener and `idr.connectivity.peers.tunnel.dhtClient = "laptop";`
on the laptop. Use `"tablet"` on the tablet. Both sides use `"default"`
when no names are given. The names keep records separate. All holders
of the PSK have the same access. IDR counts all connected holders when
deciding whether to stop looking. Give callers that do not use the DHT
a separate grant with an empty `dhtClients` and set their `dhtClient`
to `null`.

### Path selection

IDR checks the LAN first, then direct internet paths including UDP hole
punching, then TURN. One client behind a NAT can use WireGuard directly
to a public listener. When two clients share that NAT address, IDR uses
the shared UDP port to distinguish them. The optional NATS service
exchanges addresses. STUN or STUN over DTLS discovers mappings on the
same socket that carries the punched traffic. A TURN allocation is shared
by peers that need the relay.
If UDP fails, the machines can each use TURN over TLS over TCP. If all
paths fail, IDR retries. An outage of the server leaves direct paths working.
After a change of uplink, address or preferred default gateway, or on
return from sleep, IDR refreshes discovery and briefly checks unanswered
paths more often.

WireGuard uses a stable transport address per family. By default IDR
reserves `10.250.0.0/16` and `fd88:2ace:31fb::/48` in the uplink
namespace. A project can set `idr.connectivity.ipv4Prefix` and
`idr.connectivity.ipv6Prefix` in a shared role. All services on a machine
use the same pair. Machines with different prefixes can still communicate.
Changing a transport prefix leaves the mesh and etcd addresses intact.

Keep `/var/lib/private/idr-connectivity` with the installation when using
a volatile root. The IDR preset preserves it.
Give each new installation its own state, including replicas of one image.

On direct paths Linux translates the addresses without another header.
Shared UDP adds four bytes for the two ports. Relay framing costs more.
IDR accounts for that overhead when switching the WireGuard endpoint.
For changing uplinks enable [adaptive MTU](../network/README.md#adapt-wireguard-to-the-path-mtu)
at both ends. It is off by default.

### Declare another UDP service

The mesh and host etcd supply their declarations automatically. For
another UDP service, declare its listener ports on the publishing machine
and give callers the same ports and secret source. Use a protocol with
its own authentication and encryption. Connectivity authenticates the
machine introductions and leaves the service datagrams as they are.

```nix
# Alpha
top: {config, ...}: {
  imports = [top.inputs.idr.modules.nixos.connectivity];
  idr.connectivity = {
    enable = true;
    publish.tunnel = {
      psk = {sopsFile = ./tunnel.enc.json; key = "psk"; generate.wireguard.psk = true;};
      ports = [61101];
      setupPorts = [61102];
    };
  };
}
```

```nix
# Beta
top: {config, ...}: let
  host = top.self.nixosConfigurations.alpha.config;
  grant = host.idr.connectivity.publish.tunnel;
in {
  imports = [top.inputs.idr.modules.nixos.connectivity];
  idr.connectivity = {
    enable = true;
    peers.tunnel = {
      psk = grant.psk;
      inherit (grant) ports setupPorts;
      port = host.idr.connectivity.listenPort;
      addresses = ["192.0.2.11"];
      inherit (host.idr.connectivity) workspaceAddress;
    };
  };
}
```

A peer needs an address, a LAN endpoint, NATS or DHT to be found at
startup. Set `optional` for a peer that the consumer also reaches in a way
of its own.

For a generated PSK, both machines keep
[the previous value](../secrets/README.md#keep-the-previous-value-during-rotation)
for 48 hours. Run `idr-rotate-keys --generated` in the owning project and
deploy both sides in either order within 24 hours. For a manual key, set
`previousPsk.previousOf` and `previousPsk.retainFor` on both sides to
choose the overlap. Wait for it to finish before rotating again.

Use `setupPorts` only for separate exchanges such as peer registration.
Answers there do not confirm that data is getting through. Use the
first address in `peers.tunnel` in `/run/idr-connectivity/peers.json`
in the uplink namespace, keeping the service’s UDP port. For a custom WireGuard interface register it under
[`idr.network.wireguardMTU.interfaces`](../network/README.md#follow-machine-connectivity).

### Local and lab VMs

Started as [local](../../docs/local-vms.md) or [lab](../../docs/lab-vms.md)
VMs, machines find each other without settings of their own. A VM looks
for a peer at the address that the peer's VM has in the same
[workspace](../../docs/local-networking.md). The peer's endpoint carries
that address as `workspaceAddress`: host etcd exports it to its clients and to
the hosts of its other members, and the example above inherits it. A machine that sets
`idr.connectivity.lan.advertise` without `lan.interfaces` is found on the
local network instead.
To leave a machine's VM to the addresses you configure:

```nix
# Alpha
top: {...}: {
  idr.connectivity.workspaceAddress = null;
}
```

### Three UDP members without the service mesh

Run one member on each of three machines with distinct `idr.preset.base.id`
values. Give all three the same role. Replace the example IDs and uplink
addresses with your own. The shared secret admits all three machines.
The application must authenticate the sender of each vote and protect
its contents.

```nix
# nix/role/votes/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.votes;
  cfg = config.idr.roles.${meta.name};
  members = {
    "111111111111" = ["192.0.2.11" "2001:db8:1::11"];
    "222222222222" = ["192.0.2.12" "2001:db8:1::12"];
    "333333333333" = ["192.0.2.13" "2001:db8:1::13"];
  };
  me = config.idr.preset.base.id;
  grant = {
    psk = config.idr.secrets."votes-${meta.id}";
    ports = [7000];
  };
in {
  imports = [top.inputs.idr.modules.nixos.connectivity];
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    idr.secrets."votes-${meta.id}" = {sopsFile = ./votes.enc.json; key = "psk"; generate.wireguard.psk = true;};
    idr.connectivity = {
      enable = true;
      ipv4Prefix = "10.249";
      ipv6Prefix = "fd72:069c:42ae";
      publish."votes-${me}-${meta.id}" = grant;
      peers = lib.mapAttrs' (id: addresses:
        lib.nameValuePair "votes-${id}-${meta.id}" (grant // {inherit addresses;})
      ) (removeAttrs members [me]);
    };
  };
}
```

Each machine publishes one group and initiates connections to the other
two. No etcd cluster or connectivity server is needed when the machines can
reach each other directly. For LAN discovery, supply the remote machine's
`idr.connectivity.lan.endpoint` as `lan` in place of its addresses.

Use the machine ID as the member name. Listen on UDP port 7000 for both
families in the uplink namespace. A program can use wildcard sockets or
read its own addresses from `idr-connect` there. Send to the current
address for each peer in `/run/idr-connectivity/peers.json`.
For example, on the first machine the file might contain

```json
{
  "version": 1,
  "peers": {
    "votes-222222222222-<role-id>": ["fd72:69c:42ae:8a11:be42:ec14:58fa:28a8"],
    "votes-333333333333-<role-id>": ["10.249.7.19"]
  }
}
```

Read the file again when IDR replaces it after a prefix or path change.
A peer can change address family independently of the others. Keep the
configured voter list across outages. Losing contact with a voter does
not remove it from the cluster.

IDR appends the first 80 bits of the installation's public key to the
local `ipv6Prefix`. Use the same prefix on every member for a consistent
IPv6 address across the cluster. If two distinct keys give the same
address, IDR keeps the existing owner and refuses the conflicting peer.
Neither key changes. Check
`lastAddressConflict` in `idr-connectivity status` for the address.

IPv4 aliases are local to each machine. Each uses the first host address
(`10.249.0.1` here) for itself and chooses free addresses for peers. Only
the selected family carries traffic to a peer. An application that requires
fixed IP literals for every member cannot use these aliases as a static
address book across arbitrary network changes.

### Inspect a machine

Run `idr-connectivity status` on the machine to see selected addresses,
transports, availability, recent transitions, the rendezvous connection
and the relay. `stunServers` lists the last successful endpoint by address
family. `natsServer` and `turnServer` identify the connected broker and
the server holding the relay. When enabled, `dht` shows how many groups
are searching, how many peer records are available to try, and the last
successful publication and lookup in seconds since boot. Availability
indicates that signed checks have passed.

Run `idr-connectivity diagnose` for the order and results of server
attempts, the last network change, path holds and retry times. It
reads the daemon's snapshot without sending traffic. For scripts, use
`idr-connectivity diagnose --json`. Times count seconds since boot.

If `reconciliationFailed` is true, the last observation is stale.
If `networkPending` is true, check `idr-network status`. Discovery and
forwarding continue, but WireGuard endpoint and MTU updates can lag.
IDR keeps old addresses reserved until the network manager acknowledges
the change.
Repeated unanswered service traffic can cause a switch even when checks
pass. Detection takes tens of seconds, or about a minute if other
services on the same peer still answer. IDR retries the native path after
about 90 seconds. A filtered port can stall again briefly during this
retry. If the same port works promptly over shared UDP after both failures
on a remote network, IDR keeps that fallback until a network change or
prolonged silence. The timestamps in `recent` count seconds since boot. Check
`journalctl -u idr-connectivity` for failures. With
[telemetry](../telemetry/README.md) the `idr-connectivity` source reports
path counts and changes, recovery time and actions, DHT results by
address family, traffic, queue delay and drops, CPU use and traces of
changes. Alerts cover sustained outages, repeated slow recoveries,
switches, delays, resource use and lost measurements.
