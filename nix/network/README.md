## Network namespaces

The [base preset](../preset/README.md) and the [mesh](../mesh/README.md)
include the network module. On other machines, import
`top.inputs.idr.modules.nixos.network`. The module needs IPv6 for local
addresses and DNS. It defaults to off when IPv6 is disabled or in a NixOS
container. In a container with IPv6, set `idr.network.enable = true`.

### Place a service

Set the placement of a modular service in its role.

```nix
# nix/role/jobs/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
idr.network.namespaces."jobs-${meta.id}" = {};
system.services = {
  "local-${meta.id}".idr.network.placement = "root";
  "uplink-${meta.id}".idr.network.placement = "physical";
  "worker-${meta.id}".idr.network.join = "jobs-${meta.id}";
  "monitor-${meta.id}".idr.network.join = "jobs-${meta.id}";
};
```

`root` is the machine's initial namespace. `physical` contains the uplinks.
When `idr.network.physical.enable = false`, both names select root.

A mesh workload already owns a namespace. To join it, use its full systemd
unit name without `.service`. Joining shares the network, including the mesh
address, ports, DNS and all access. Credentials stay separate. Use each
service's [telemetry endpoints](../telemetry/README.md#what-the-collector-reaches).

Declare network settings on the namespace or in a service's `idr.network`.
IDR combines the settings of all enabled members. A service can read its
namespace name from `idr.network.namespace`.

### Connect two namespaces

On the receiver, give the other namespace the ports it may reach. One end
can declare the link for both. This example lets workers connect to the
storage namespace of the archive role. Storage can reply. It needs a grant
on the jobs namespace to start a connection there.

```nix
# nix/role/jobs/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
# Here archive is top.self.idr.meta.roles.archive.
idr.network.namespaces."storage-${archive.id}".links."jobs-${meta.id}".inbound = {
  api = {proto = "tcp"; port = 9080; localAddresses = ["192.0.2.8"];};
  media = {proto = "udp"; port = {from = 8100; to = 8109;};};
};
```

```nix
# In the worker service, which joins the jobs namespace, with archive as above
idr.network.links."storage-${archive.id}" = {
  names = ["assets.example.com"];
  ipv4.enable = true;
};
```

Entries in `inbound`, `routes`, `publish`, `proxies` and `natSources` have
names. Modules that set the same name on the same service and link
configure one entry. To disable an imported entry, set its `enable` to
`false`, for example `inbound.media.enable = false;` on the same link.

The worker can use `assets.example.com` or `storage-<role-id>.link.idr`, with
the ID of the archive role. A namespace name that fits in one DNS label gets
this second name automatically. The key after `links` always names a
namespace. A local link and a [mesh peer](../mesh/README.md#links) grant
access independently.

With `localAddresses`, a process in the jobs namespace can also use the same
port at `192.0.2.8`, for example when that address belongs to a separate
uplink. The client needs a route to the address. IDR redirects only local
connections and storage sees the client's namespace address. Use a
[socket proxy](#proxy-individual-sockets) for IPv6 loopback (`::1`).

Each namespace has a stable local IPv6 address. Request IPv4 at either
end, or on the namespace for all its links. An IPv4 route or publication
also enables IPv4. Read the peer address in a service with
`config.idr.network.links.<namespace>.ipv6.peerAddress` or
`ipv4.peerAddress`. The IPv4 value is `null` on an IPv6-only link, even if
the peer uses IPv4 on another link. On the machine, read the namespace
addresses from `config.idr.network.addresses.<namespace>.ipv6` and `.ipv4`.

If a local prefix overlaps an existing network, choose another on that
machine. An explicit address takes precedence over the generated address.

```nix
# nix/machine/<name>/configuration.nix
top: {...}: {
  idr.network = {
    addressing.ipv6Prefix = "fdcd:4075:971a::/64";
    addressing.ipv4Prefix = "10.204.0.0/16";
    namespaces."storage-${top.self.idr.meta.roles.archive.id}".ipv4.address = "10.204.2.7";
  };
}
```

### Route traffic

Give the consumer a route through another namespace. Use a gateway for
traffic outside the machine. For example, let an HTTPS gateway reach its
upstreams through the uplink.

```nix
# nix/role/egress/nixos-module.nix, in the egress service
idr.network = {
  dns.upstream = "physical";
  links.physical.routes = top.idr-lib.uplinkRoutes {
    https = {proto = "tcp"; port = 443;};
    mirror = {proto = "tcp"; port = 8443; destinations = ["192.0.2.0/24"]; interface = "eth1";};
  };
};
```

`uplinkRoutes` defaults to `masquerade = true` to use the outgoing
interface's address. By default, it allows all IPv4 and IPv6 destinations.
Set `destinations` to restrict a route. For a routed network with a return
path, give `routes` directly.

```nix
# nix/role/jobs/nixos-module.nix, in idr.network.namespaces."jobs-${meta.id}"
links."router-${top.self.idr.meta.roles.router.id}".routes.office = {
  destinations = ["10.17.0.0/16"];
  priority = 500;
};
```

Routes and publications through `root` need the nftables firewall with
`networking.firewall.filterForward = true`. This includes `physical` when
it shares the root namespace. Withdrawing a route can interrupt connections
that use it. Keep forward filtering enabled while published TCP connections
drain. IDR restores the forwarding settings it changed once the last route
and publication through root are gone and published connections finish.

The lowest priority number wins. Ties go to the longest prefix, then
a matching protocol and then the narrowest port range. The selected
route must work for the connection to succeed. An `interface` restricts
the outgoing interface in the peer namespace.

### Route an attached network

A host acting as a gateway for guests on a bridge can share its uplink
routes. Declare the bridge's return path and the sources allowed to use it.

```nix
top: {...}: {
  networking.firewall.filterForward = true;
  idr.network.namespaces.root = {
    mainTablePrefixes = ["10.128.0.0/12"];
    links.physical = {
      routes = top.idr-lib.uplinkRoutes {internet = {};};
      natSources.guests.sources = ["10.128.0.0/12"];
    };
  };
}
```

`mainTablePrefixes` checks the main routing table for a non-default route
before selecting a gateway. `natSources` translates the listed sources to
the namespace address for traffic allowed through the peer. The entry name
selects the incoming interface unless you set `interface`. IDR MicroVM
hosts declare both for their private bridge when guest NAT is enabled.

### Publish ports

On the receiver, select where clients connect. In this example, the
gateway receives TCP on port 443 when a client from `198.51.100.0/24`
connects to `192.0.2.10:8443` on `eth1` in `physical`. It receives UDP
on the original ports.

```nix
# nix/role/ingress/nixos-module.nix, in the ingress service
idr.network.links.physical.publish = {
  https = {
    proto = "tcp";
    address = "192.0.2.10";
    interface = "eth1";
    sources = ["198.51.100.0/24"];
    port = 8443;
    targetPort = 443;
  };
  media = {
    proto = "udp";
    port = {from = 50000; to = 50100;};
    sources = ["0.0.0.0/0" "::/0"];
  };
};
```

Each enabled publication needs at least one address or network in `sources`.
Use `"0.0.0.0/0"` for all IPv4 clients, `"::/0"` for all IPv6 clients, or
`top.idr-lib.allNetworks` for both. If you set `address`, use only sources
of the same address family.

Nix combines source lists for the same publication at the same priority.
An ordinary assignment replaces a `lib.mkDefault` list. If a module supplies
the example above, use `lib.mkForce` to replace its HTTPS sources.

```nix
# nix/role/ingress/nixos-module.nix, in the ingress service
idr.network.links.physical.publish = {
  https.sources = lib.mkForce ["192.0.2.44"];
  media.enable = false;
};
```

The receiver sees the client address. Replies use the same link unless you set
`symmetric = false`. A process in the publishing namespace needs
[`inbound`](#connect-two-namespaces) to reach the receiver locally.

To publish a gateway in root, set `idr.network.namespaces.root.links.physical.publish`.
The [base preset](../preset/README.md#base-preset) publishes management SSH
automatically. Restrict it with `idr.network.physical.ssh.sources` and leave
its ports out of application publications.
To move a port between publications, transfer its declaration in one
deployment. New TCP connections and UDP datagrams go to the new receiver.
Keep the old receiver and its publishing interface active until the TCP
connections finish.

To change a receiver's local address, first withdraw publications that
use it. Wait for `idr-network status` to show zero draining links before
deploying the new address.

When you first publish a port that already receives UDP traffic locally,
existing flows can keep reaching the local listener until they go idle
and expire. Clients can switch immediately by using a new source port.

### Resolve names

By default a namespace, `root` included, resolves only local names and sends no
DNS query. Resolve external names where the traffic leaves: give the gateway
that forwards it an upstream. The modules for gateways with destinations of
their own, such as Envoy's forward proxy, KumoMTA and the SIP gateway, use
`physical` unless you set another one. Declare an upstream for all other names,
or for a single DNS suffix.

```nix
# nix/role/jobs/nixos-module.nix, in idr.network.namespaces."jobs-${meta.id}"
dns = {
  upstream = "physical";
  zones."internal.example.com" = {
    upstream = "router-${top.self.idr.meta.roles.router.id}";
    nameservers = ["10.17.0.53"];
  };
};
```

```nix
# In the worker service, written as {config, ...}: { ... }
idr.network.onResolversChange = "reload";
systemd.service.environment.DNS_SERVER = config.idr.network.resolver;
```

An upstream uses that namespace's resolver. The one in `physical` queries the
DNS servers of the uplinks: static `dns`, DHCP and router advertisements.
Explicit `nameservers` send queries to those addresses instead, from the
upstream namespace, by default `physical`. To give all namespaces with the
upstream `physical` or `root` the same servers, set the machine's
`idr.network.dns.nameservers` (default `networking.nameservers`). DNS access
grants no route to the resolved addresses.

For host processes that need external names, declare an upstream for `root`:

```nix
{
  idr.network.namespaces.root.dns.upstream = "physical";
}
```

`networking.nameservers` also gives `root` and `physical` these servers
directly. Programs placed in `physical` use its resolver. Without a separate
`physical`, root holds the uplinks and uses their servers.

For programs that query DNS directly, `idr.network.resolver` gives the
private namespace's resolver IPv6 address. It is null in the host namespaces
and when IDR networking is disabled.

Private namespaces get localhost and the machine's loopback names in
`127.0.0.0/24` and `::1`. A default upstream also makes the machine's
non-loopback hosts available. IDR updates each namespace's `/etc/hosts`
during deployment, including for running services.
If a program reads its resolver file only
on startup, choose `"restart"`. Use `"reload"` if a reload reads the file.
The default is `"none"`. Changing upstream servers updates CoreDNS.
Changing the DNS prefix also changes the systemd address allowlist and
can restart private services.

### Proxy individual sockets

A proxy listens in one namespace and connects from the other. The target
sees the proxy as its client. A proxy alone gives neither side an IP route
to the other. The following listeners are in the jobs namespace.

```nix
# nix/role/jobs/nixos-module.nix, in idr.network.namespaces."jobs-${meta.id}"
links."storage-${top.self.idr.meta.roles.archive.id}".proxies = {
  admin = {listen = "127.0.0.1:9999"; target = "[::1]:9080";};
  events = {proto = "udp"; listen = "127.0.0.1:9053"; target = "127.0.0.1:9054";};
  socket = {listen = "/run/jobs-${meta.id}/storage.sock"; listenGroup = "workers-${meta.id}"; target = "127.0.0.1:9080";};
  files = {host = "files.example.com"; port = 443;};
};
```

Use `listenOnPeer = true` to reverse the direction. A stream endpoint
can be a Unix socket. Network namespaces share socket paths. Only root
can use a Unix listener unless you set `listenGroup` to a group of the
machine. Give the proxy `targetGroup` for a protected Unix destination.

With `host` and `port`, applications use the original name, port and TLS
settings. IDR maps the name to loopback in the caller and resolves it
again in the destination namespace. Each UDP client has a session until
`idleSeconds` elapse without traffic. When a client's datagrams go
unanswered for that long, the proxy resolves the name again and moves to a
new address if the current one is gone. `maxConnections` limits concurrent
clients per proxy.

### Assign interfaces

Assign a dedicated NIC by MAC address in the machine configuration.
For a virtual interface, name its parent on the uplink side.

```nix
# nix/machine/<name>/configuration.nix
# Here storage is "storage-${top.self.idr.meta.roles.archive.id}".
idr.network.interfaces = {
  data = {
    namespace = storage;
    match.macAddress = "02:00:00:00:00:01";
    addresses = ["10.17.0.4/24"];
  };
  backup = {
    namespace = storage;
    kind = "macvlan";
    parent = "eth1";
    required = false;
  };
};
idr.network.namespaces.${storage} = {
  firewall.uplinkInput = ''iifname "data" tcp dport 9080 accept'';
  networkd.networks."20-backup" = {
    matchConfig.Name = "backup";
    networkConfig.DHCP = "yes";
  };
};
```

```nix
# nix/role/archive/nixos-module.nix, in the archive service
idr.network = {
  join = "storage-${meta.id}";
  interfaces.backup.required = true;
};
```

A dedicated device moves into the namespace. When you release it, IDR
returns it to root if its original name is in `physical.excludedInterfaces`
or physical networking is disabled. Other devices return to `physical`
as uplinks. `macvlan` and `ipvlan`
leave the parent in place. The default modes are `bridge` and `l2`
respectively. Use `networkd.networks` and `networkd.netdevs` as you
would use `systemd.network` on the machine. The first matching network
file wins. The `addresses` shorthand supplies a `90-idr-<name>.network`
file.

On assigned interfaces and networkd devices, allow incoming connections
with `firewall.uplinkInput`. IDR permits replies, DHCP responses and IPv6
neighbor discovery by default.

### Adapt WireGuard to the path MTU

By default, WireGuard uses the configured interface MTU. On machines with
changing uplinks, enable per-peer adjustment in the machine configuration.
The mesh and host etcd supply their interfaces automatically.

```nix
{
  idr.network.wireguardMTU.enable = true;
}
```

Enable it at both ends of a mesh connection for active probes. With a
1500-byte LAN path, the inner IP packet can use 1440 bytes over IPv4 or
1420 over IPv6. If one peer's IPv6 path drops to 1400, only that peer
drops to 1320. Leave the machine-wide cap at 1500 in this example.

To register another interface, name the namespace holding the interface
and the one where WireGuard opened its UDP socket.

```nix
# nix/machine/<name>/configuration.nix
top: {...}: {
  idr.network.wireguardMTU = {
    enable = true;
    maxPathMTU = 1500;
    interfaces.office = {
      interface = "wg-office";
      namespace = "jobs-${top.self.idr.meta.roles.jobs.id}";
      transportNamespace = "physical";
      fallbackMTU = 1420;
    };
  };
}
```

Use individual `/32` or `/128` allowed IPs and direct main-table routes
through the interface. A route can cover several peers. Give an existing
host route a metric above 1 so IDR can add its own route alongside it.
Omit `fallbackMTU` to keep the existing device MTU as a ceiling. Set it
to the device's usual MTU to let IDR raise it when all peers have such
routes. For IPv4, IDR raises it only for peers on the uplink's own subnet
reached directly over ARP. A router can silently fragment packets.
IDR keeps the device MTU when changing it could alter an existing IPv6
route limit. Use `mtu lock` on that route to let other peers grow independently.
Override `maxPathMTU` on an interface to use a different outer limit.
The mesh registers `interfaces.mesh-<service name>` and host etcd registers
`interfaces.etcd`. To exclude the workload `app`, set
`idr.network.wireguardMTU.interfaces."mesh-app-${meta.id}".enable = false;`
in its role.

IDR follows route and uplink changes. WireGuard can add a peer or learn a
new endpoint without a route change. Until the next full scan (normally
within 30 seconds), a new peer can inherit the larger device MTU and a
roaming peer can keep its previous MTU. At startup and after an endpoint
change, probes wait for fresh incoming traffic. A smaller limit learned
by probing follows the peer until a larger packet gets through.

IDR sends tagged ICMP echoes through active tunnels to discover smaller
upstream limits. It rechecks a reduced path after a minute and gradually
increases the interval to at most 30 minutes for persistent limits or
unanswered probes. Allow echo requests and replies inside a custom tunnel
for this check. If the peer never answers, the kernel limits still apply.
A path that cannot carry the inner IPv6 minimum of 1280 bytes plus the
tunnel headers may need outer fragmentation.

Inspect the effective route with
`ip -n idr-mesh-app-<role-id> -6 route get <peer>` for the workload `app`.
A route without an MTU uses the device MTU.
`idr-network status` reports lookups, changes and probe rounds under
`observed.wireguardMTU`. IDR reports MTU failures separately under
`observed.wireguardMTUErrors` and retries them while the network operates.
Set `idr.network.wireguardMTU.enable = false` to
remove the managed routes. IDR restores each fallback MTU when the
device can change without altering another route's limit.

### Follow machine connectivity

With [machine connectivity](../connectivity/README.md), each remote machine has one stable
IPv4 and one stable IPv6 address, and the connectivity service selects one
of them. For the interfaces registered under
`idr.network.wireguardMTU.interfaces`, IDR points every peer at the
selected address and keeps its port. A quiet peer sends a keepalive after
the move, so the remote end learns the new address too.

This also works with `idr.network.wireguardMTU.enable = false`. A direct
path then keeps the configured MTU, and only a path that adds headers of
its own gets a smaller route. With a 1420-byte interface and a 1500-byte
path, that is 1416 bytes over a shared UDP path and 1412 over TURN. With
per-peer adjustment enabled, IDR follows the uplink behind the stable
address instead.

Give peers individual `/32` or `/128` allowed IPs here as well. IDR moves a
peer with a wider range, but cannot lower the size of its packets. While no
path file is available, IDR leaves the endpoints as they are. It moves a
peer that is added later within 30 seconds.

When a peer expires or you change `idr.connectivity.ipv4Prefix` or
`idr.connectivity.ipv6Prefix`, IDR moves registered peers off the old
addresses, even on an interface that is down. Until a path returns,
WireGuard can show the machine's stable IPv6 address on an IPv4-only
network. Traffic resumes over the selected family.

`idr-network status` shows the published and applied generation under
`observed.connectivity`, and counts moved peers under
`observed.wireguardMTU.switches`.

### Filter traffic and confine services

Use link rules to refine access. Use a table for rules that apply across
the namespace. Select devices by name so the rules can load before the
devices exist.

```nix
# nix/machine/<name>/configuration.nix
idr.network.physical.extraForwardRules = ''
  iifname "hotspot" oifname "wan" ip saddr 192.168.10.0/24 accept
  iifname "wan" oifname "hotspot" ct state established,related accept
'';

# nix/role/archive/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
idr.network.namespaces."storage-${meta.id}" = {
  links."jobs-${top.self.idr.meta.roles.jobs.id}".firewall.input = "tcp dport 9080 ct state new limit rate over 50/second drop";
  nftables.tables.limits.content = ''
    chain input {
      type filter hook input priority filter; policy accept;
      tcp dport 9080 ct state new limit rate over 100/second drop
    }
  '';
};
```

```nix
# In the archive service
idr.network = {
  join = "storage-${meta.id}";
  units = ["helper"];
  keepCapabilities.services.helper = ["CAP_NET_RAW"];
};
```

`firewall.input` runs before `inbound`, on connections from the peer
namespace itself: it does not see the clients of a published port.
`firewall.output` filters traffic to the peer, except what `natSources`
translates. A table can further restrict access. The peer still checks
the source and its own grants.

Use `physical.extraForwardRules` for forwarding between interfaces inside
the physical namespace, such as a hotspot and its uplink. For translation,
add a NAT table under `idr.network.namespaces.physical.nftables.tables`.

In a private namespace IDR removes `CAP_NET_ADMIN`, `CAP_NET_RAW` and
`CAP_SYS_ADMIN`. Keep a capability for the main unit with
`keepCapabilities.service`. Set `confine = false` only for programs that
need to manage namespaces. Privileged processes can then leave the namespace.

### Startup and changes

A namespace stays in place while declared. Run `idr-network status` to
see addresses, devices, pending resources and errors. Use the namespace
path with `nsenter --net=<path>`.

Starting a service also starts the proxy sockets in its namespace.
Services wait for required links and interfaces, including addresses set
with `addresses`. They can start without carrier, DHCP, remote peers or
internet access. A requirement on a namespace applies to every member. A service
requirement holds up only that service. In the interface example, only
`archive` waits for `backup`. If a peer can be disabled, set `required = false`
on the link.

Use the usual NixOS deployment. Link rules, routes and publications change
while applications run. Management SSH takes effect during network preparation.
A publisher switches its application ports together once all
units in the receiving namespaces have their network prerequisites. After
a boot it opens each receiver's ports as soon as that receiver is ready.
A change of `systemd.network.config` restarts the uplinks' networkd,
`idr-physical-networkd.service`, in under a second. Addresses, routes
and open connections stay, except an uplink's temporary IPv6 address:
networkd replaces it, which ends the connections from it. A lookup
through `physical` that is not cached can fail meanwhile. A change of
`systemd.network.networks` only reloads it. networkd removes routes that
another program, such as a routing daemon, adds to an uplink. To keep them, set
`systemd.network.config.networkConfig.ManageForeignRoutes = false`:
networkd then also keeps a route it made before a restart after you
withdraw that route.
Losing a link does not stop running applications. IDR retries
failed changes and reports them. A switch fails if required resources
stay unavailable past `activationTimeoutSeconds`. The deployment tool
controls rollback.

A running process keeps its namespace across a reload. When changing
`join` or `placement`, let NixOS restart the unit. For a unit with
`reloadIfChanged = true`, disable that setting for the move.

A network change triggers a check of the affected namespaces and their
direct peers. IDR ignores changes to unrelated nftables tables. A switch
with the same network configuration can reuse a successful check. A full
scan still runs after `reconcileSeconds` (30 by default), even during a
stream of changes. In `idr-network status`, `observed.scanned` lists the
namespaces checked in the latest pass.

Use `journalctl -u idr-networkd` for changes. With a
[telemetry collector](../telemetry/README.md), the `network` source supplies
link and proxy metrics, alerts and the **Network namespaces** dashboard.
Compare CPU cores with the fraction of time spent reconciling. The
dashboard also shows notifications, scan triggers, phase timings and the
last prepare and commit waits. The counters include passes that finish
between scrapes. In Tempo, search for service `idr-networkd` and operation
`network.reconcile` to see the phases of a pass, or `network.prepare` and
`network.commit` for the waits during a switch.

The default rules flag scans of at least 10 seconds, failed waits or waits
over 10 seconds, and sustained use of more than half a core or 65% of
wall time. They also flag answered WireGuard probe rounds averaging over
30 seconds including queue time. Adjust them under
`idr.telemetry.sources.network.alerts.idr-network.rules`.
