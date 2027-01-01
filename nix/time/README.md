## Time synchronization

The [base preset](../preset/README.md#base-preset) runs Chrony as
`system.services.clock` on hosts and microVMs. The examples below configure
that service. Without the base preset, import the time service in the role.

```nix
top: {...}: {
  system.services.clock.imports = [top.inputs.idr.modules.service.time];
}
```

On a host, the service uses NTP server names and IP addresses from networkd, including
those accepted from DHCP. There is no default pool. Without an advertised
or configured source, the clock runs unsynchronized. In a
[microVM](../../docs/microvm.md#clock) the service takes time from the host
instead. At boot, units ordered after `time-sync.target` wait up to 30
seconds for the first correction. Chrony keeps trying after that.

By default `idr.time.setClock = true`. The service that sets the clock
disables `systemd-timesyncd`. Only one service per machine can set its
clock. If an existing role does this under a different service name, set
`idr.preset.base.clock.enable = false`. Set `idr.time.setClock = false`
on each additional service. It can still serve time from its own sources.
Each instance has its own namespace and state.

### Choose sources

Give `servers` the arguments to Chrony's
[`server` directive](https://chrony-project.org/doc/4.9/chrony.conf.html#server).
IDR derives the network routes, DNS access and source priorities from
these entries. Put other directives in `extraConfig`. This service can
reach the private servers before the mesh is available.

```nix
{
  system.services.clock.idr.time = {
    servers = ["10.20.0.10" "10.20.0.11"];
    fallbackDelaySeconds = 60;
    extraConfig = "maxdistance 1";
  };
}
```

Chrony prefers trusted mesh gateways to configured servers. It can take
eight missed polls to detect an outage. Once Chrony reports all those
sources unavailable for a minute, the service adds the uplink servers.
It removes them again when a higher priority source returns. With only
the uplink there is no wait. Use distinct IPs for different sources,
including servers named by DNS.

To give the uplink its own time sources, add `ntp` to its existing network.

```nix
{
  systemd.network.networks."10-uplink" = {
    matchConfig.Name = "eth0";
    ntp = ["time.example.net" "10.20.0.20"];
  };
}
```

A hostname here enables the `physical` DNS upstream for time services that
use the uplink. Chrony resolves the name in its own namespace when it uses
the source. If the names come only from DHCP, set
`system.services.clock.idr.network.dns.upstream = "physical"` to allow
external lookups.

Use `uplink = false` wherever the network operator should have no say in
the time, including on gateways. To keep static networkd servers while
ignoring DHCP time, set `dhcpV4Config.UseNTP` and `dhcpV6Config.UseNTP` to
`false` on the uplink's `systemd.network.networks` entry.

### Serve a mesh

In the role of a machine called `tardis`, give `clock` a
[mesh](../mesh/README.md) identity and declare the clients allowed to use
it. Both sides need access to the
[PSK source](../secrets/README.md#secrets-in-module-options). The gateway's
role and the role of its clients declare the IDs in their
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/time/flake-module.nix
idr.meta.roles.time.clockId = "111111111111";

# nix/role/cluster/flake-module.nix
idr.meta.roles.cluster.clockId = "222222222222";
```

```nix
# nix/role/time/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
system.services.clock = {
  idr.mesh.id = meta.clockId;
  idr.time = {
    servers = ["time.cloudflare.com nts"];
    uplink = false;
    port = 123;
    clients.cluster = {
      meshId = top.self.idr.meta.roles.cluster.clockId;
      psk = {sopsFile = ./time.enc.json; key = "psk"; generate.wireguard.psk = true;};
    };
  };
};
```

The gateway grants the client's mesh ID access to its UDP port and lets
Chrony answer that client. It publishes no port on the physical network.
The upstream name enables DNS for this service. Network Time Security
(`nts`) uses TCP 4460 for key exchange and UDP 123 for NTP. It needs a
clock close enough to validate the server's certificate.

On each client, import the gateway's client declaration into `clock`.

```nix
# nix/role/cluster/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
system.services.clock = {
  imports = [top.self.nixosConfigurations.tardis.config.system.services.clock.idr.time.clients.cluster.module];
  idr.time = {
    servers = ["10.20.0.10"];
    uplink = false;
  };
};
```

The client declaration sets the client's mesh ID, peers it with the
gateway and sets `idr.time.meshServers.<id>.port`, with the gateway's ID,
from the gateway. To add replicas, run the same gateway role on more
machines. The client follows all ready instances of that ID.

Keep a trusted private server if clock error at boot could prevent mesh
discovery. Chrony trusts mesh gateways and authenticated servers. A
disagreement between them can prevent synchronization. Plain NTP relies on
the network path and can take over if authenticated servers go offline.
To require authentication for every upstream, use only NTS servers and
disable uplink time.

### Check the clock

Inspect a service as root with `chronyc` from the Chrony package. A star
marks the selected source.

```sh
chronyc -n -h /run/idr-time-clock/control sources
```

With a [telemetry collector](../telemetry/README.md), `idr_time_selected`
shows whether the service follows the host, mesh, configured servers or
uplink. Alerts cover clock error, missing sources, prolonged fallback,
stale measurements and the cost of tracking the sources.
