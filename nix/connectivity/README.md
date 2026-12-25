## Machine connectivity

Use `idr.connectivity` when a machine can move, has no stable public
address, or needs a fallback for blocked UDP ports. A single daemon finds
paths for the [service mesh](../mesh/README.md) and
[clients of host etcd](../etcd/admission/README.md). On a LAN you can start
with just the machines themselves. No external service is configured by
default.

### One member and two clients

Alpha hosts etcd. Beta and Gamma each get a client group. Keep
the member's private key and root password in a file only Alpha can
read. Generate the WireGuard key pair and the two group PSKs as described
in [Clients of a host member](../etcd/admission/README.md). Give each
group its own SOPS file.

```nix
# Alpha
top: {config, lib, ...}: let
  machines = top.self.nixosConfigurations;
  member = config.system.services.etcd-main.idr.etcd;
in {
  imports = with top.inputs.idr.modules.nixos; [etcd mesh];
  idr.connectivity.lan.advertise = true;
  idr.network.wireguardMTU.enable = true;
  disko.devices.zpool.p1.datasets.etcd-main.type = "zfs_fs";
  system.services.etcd-main = {
    imports = [top.inputs.idr.modules.service.etcd];
    idr.dataDirs.default = {path = "/p1/etcd-main"; requiredMount = true;};
    idr.etcd = {
      mode = "host";
      cluster = "main";
      name = "alpha";
      clusterToken = "example-main";
      clientNetwork = {
        privateKey = {sopsFile = ./member.enc.json; key = "private";};
        publicKey = "<WireGuard public key>";
      };
      clients.beta.psk = {sopsFile = ./beta.enc.json; key = "psk";};
      clients.gamma.psk = {sopsFile = ./gamma.enc.json; key = "psk";};
    };
  };
  idr.etcd.clusters.main.rbac = lib.mkMerge [
    {rootPassword = {sopsFile = ./member.enc.json; key = "root";};}
    (top.idr-lib.meshRbac "main" machines)
  ];
  idr.mesh = {
    enable = true;
    etcd.main = {
      ipv6Prefix = "fddf:31c2:9a73";
      endpoints.alpha = member.localEndpoint;
      username = "alpha-mesh";
      password = {sopsFile = ./alpha.enc.json; key = "mesh";};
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
  member = host.system.services.etcd-main.idr.etcd;
in {
  imports = [top.inputs.idr.modules.nixos.mesh];
  idr.network.wireguardMTU.enable = true;
  idr.mesh = {
    enable = true;
    etcd.main = {
      ipv6Prefix = "fddf:31c2:9a73";
      endpoints.alpha = member.clients.beta.endpoint;
      username = "beta-mesh";
      password = {sopsFile = ./beta.enc.json; key = "mesh";};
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

When neither machine can be reached, give each one the endpoint of a
[connectivity server you run](server/README.md). They can use different
groups on the same server. These settings also work for a machine using
only the mesh. A remote host etcd endpoint enables connectivity itself.

```nix
# Beta, for an optional server on a machine called public
top: {...}: let
  server = top.self.nixosConfigurations.public.config.system.services.connectivity;
in {
  imports = [top.inputs.idr.modules.nixos.connectivity];
  idr.connectivity = {
    enable = true;
    server = server.idr.connectivity.clients.beta.endpoint;
    portMapping.enable = true;
  };
}
```

The default `server = null` uses neither a rendezvous service nor a relay.
Port mapping is also off by default. Enable it on networks where you want
to request and renew a mapping for the shared UDP port using PCP, NAT-PMP
or UPnP. It can run independently of the server.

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
      psk = {sopsFile = ./tunnel.enc.json; key = "psk";};
      previousPsk = {
        previousOf = config.idr.connectivity.publish.tunnel.psk;
        retainFor = 86400;
      };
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
      psk = top.idr-lib.secretSourceOf grant.psk;
      previousPsk = {
        previousOf = config.idr.connectivity.peers.tunnel.psk;
        retainFor = 86400;
      };
      inherit (grant) ports setupPorts;
      port = host.idr.connectivity.listenPort;
      addresses = ["192.0.2.11"];
    };
  };
}
```

For rotation, both machines use [the previous value](../secrets/README.md#keep-the-previous-value-during-rotation)
alongside the current PSK. Change the PSK and deploy both sides within
`retainFor`, in either order. Wait for the overlap to finish before
rotating again.

Use `setupPorts` only for separate exchanges such as peer registration.
Answers there do not confirm that data is getting through. Use the
first address in `peers.tunnel` in `/run/idr-connectivity/peers.json`
in the uplink namespace, keeping the service’s UDP port. For a custom WireGuard interface register it under
[`idr.network.wireguardMTU.interfaces`](../network/README.md#follow-machine-connectivity).

### Three UDP members without the service mesh

Run one member on each of three machines with distinct `idr.preset.base.id`
values. Give all three the same role. Replace the example IDs and uplink
addresses with your own. The shared secret admits all three machines.
The application must authenticate the sender of each vote and protect
its contents.

```nix
top: {config, lib, ...}: let
  members = {
    "111111111111" = ["192.0.2.11" "2001:db8:1::11"];
    "222222222222" = ["192.0.2.12" "2001:db8:1::12"];
    "333333333333" = ["192.0.2.13" "2001:db8:1::13"];
  };
  me = config.idr.preset.base.id;
  grant = {
    psk = config.idr.secrets.votes;
    previousPsk = config.idr.secrets.votes-previous;
    ports = [7000];
  };
in {
  imports = [top.inputs.idr.modules.nixos.connectivity];
  idr.secrets.votes = {sopsFile = ./votes.enc.json; key = "psk";};
  idr.secrets.votes-previous = {
    previousOf = config.idr.secrets.votes;
    retainFor = 86400;
  };
  idr.connectivity = {
    enable = true;
    ipv4Prefix = "10.249";
    ipv6Prefix = "fd72:069c:42ae";
    publish."votes-${me}" = grant;
    peers = lib.mapAttrs' (id: addresses:
      lib.nameValuePair "votes-${id}" (grant // {inherit addresses;})
    ) (removeAttrs members [me]);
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
    "votes-222222222222": ["fd72:69c:42ae:8a11:be42:ec14:58fa:28a8"],
    "votes-333333333333": ["10.249.7.19"]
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
and the relay. Availability indicates that signed checks have passed.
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
path counts and changes, recovery time, traffic, queue delay and drops,
CPU use and traces of changes. Alerts cover sustained outages, repeated
switches, delays, resource use and lost measurements.
