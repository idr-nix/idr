## Time synchronization

Import the time service in a role to run Chrony. The automatic machine
module leaves the existing time client in place until a service takes
over the clock.

```nix
top: {...}: {
  system.services.clock.imports = [top.inputs.idr.modules.service.time];
}
```

On a host, this uses NTP server IP addresses from networkd, including
those accepted from DHCP. There is no default pool. In a
[microVM](../../docs/microvm.md#clock) the service takes time from the host
instead.

By default `idr.time.setClock = true`. Only one service per machine can set
its clock. Set `idr.time.setClock = false` on each additional service. It
can still serve time from its own sources. Each instance has its own
namespace and state.

### Choose sources

Give `servers` the arguments to Chrony's
[`server` directive](https://chrony-project.org/doc/4.9/chrony.conf.html#server).
IDR derives the network routes, DNS access and source priorities from
these entries. Put other directives in `extraConfig`. This service can
reach the private servers before the mesh is available.

```nix
top: {...}: {
  system.services.clock = {
    imports = [top.inputs.idr.modules.service.time];
    idr.time = {
      servers = ["10.20.0.10" "10.20.0.11"];
      fallbackDelaySeconds = 60;
      extraConfig = "maxdistance 1";
    };
  };
}
```

Chrony prefers trusted mesh gateways to configured servers. It can take
eight missed polls to detect an outage. Once Chrony reports all those
sources unavailable for a minute, the service adds the uplink servers.
It removes them again when a higher priority source returns. With only
the uplink there is no wait. Use distinct IPs for different sources,
including servers named by DNS.

Use `uplink = false` wherever the network operator should have no say in
the time, including on gateways. To keep static networkd servers while
ignoring DHCP time, set `dhcpV4Config.UseNTP` and `dhcpV6Config.UseNTP` to
`false` on the uplink's `systemd.network.networks` entry.

### Serve a mesh

On a machine called `tardis`, give `clock` a [mesh](../mesh/README.md)
identity and declare the clients allowed to use it. Both sides need access
to the [PSK source](../secrets/README.md#secrets-in-module-options).

```nix
top: {...}: {
  system.services.clock = {
    imports = [top.inputs.idr.modules.service.time];
    idr.mesh.id = "111111111111";
    idr.time = {
      servers = ["time.cloudflare.com nts"];
      uplink = false;
      port = 123;
      clients.cluster = {
        meshId = "222222222222";
        psk = {sopsFile = ./time.enc.json; key = "psk";};
      };
    };
  };
}
```

The gateway grants the client's mesh ID access to its UDP port and lets
Chrony answer that client. It publishes no port on the physical network.
The upstream name enables DNS for this service. Network Time Security
(`nts`) uses TCP 4460 for key exchange and UDP 123 for NTP. It needs a
clock close enough to validate the server's certificate.

Import both the service and the gateway's client declaration on each client.

```nix
top: {...}: let
  gateway = top.self.nixosConfigurations.tardis.config.system.services.clock;
in {
  system.services.host-clock = {
    imports = [
      top.inputs.idr.modules.service.time
      gateway.idr.time.clients.cluster.module
    ];
    idr.time = {
      servers = ["10.20.0.10"];
      uplink = false;
    };
  };
}
```

The first import runs Chrony. The second sets the client's mesh ID, peers
it with the gateway and sets `idr.time.meshServers."111111111111".port`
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
chronyc -n -h /run/idr-time-host-clock/control sources
```

With a [telemetry collector](../telemetry/README.md), `idr_time_selected`
shows whether the service follows the host, mesh, configured servers or
uplink. Alerts cover clock error, missing sources, prolonged fallback,
stale measurements and the cost of tracking the sources.
