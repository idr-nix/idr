## PowerDNS Recursor

Run the same resolver role on two or more machines. Each instance
answers queries and keeps its own cache. Clients discover ready
instances by the role's mesh ID. The [authoritative server](../pdns/README.md)
can serve zones to the recursors, or you can use any DNS authority.

### DNS for mesh workloads

The recursors are DNS gateways. To resolve names starting at the DNS
root they need outbound UDP and TCP to port 53 on arbitrary nameservers.
Their only mesh client in this example is the checkout service.

```nix
# In the resolver role, resolverId and checkoutId are the services' mesh IDs.
system.services.resolver = {
  imports = [top.inputs.idr.modules.service.pdns-recursor];
  idr.mesh = {
    id = resolverId;
    rolling.enable = true;
  };
  idr.network.links.physical.routes = top.idr-lib.uplinkRoutes {
    udp = {proto = "udp"; port = 53;};
    tcp = {proto = "tcp"; port = 53;};
  };
  idr.pdns-recursor = {
    settings.dnssec.validation = "validate";
    clients.checkout = {
      meshId = checkoutId;
      psk = {
        sopsFile = ./checkout.enc.json;
        key = "psk";
        generate.wireguard.psk = true;
      };
    };
  };
};
```

[Generate the PSK](../secrets/README.md#generate-a-sops-value) once for
the role. Import the client module from one replica. It grants both
protocols on `settings.incoming.port` (53 by default) across all replicas.

```nix
# In the checkout role, alongside the application process
system.services.checkout = {
  imports = [
    top.self.nixosConfigurations.dns1.config.system.services.resolver.idr.pdns-recursor.clients.checkout.module
  ];
  idr.pdns-recursor-client.checkout.forward = ["."];
};
```

`["."]` forwards the namespace's non-local queries. Mesh names still
resolve locally. To forward only selected suffixes, set
`forward = ["example.com" "example.net"];`. When importing several
resolver roles into one application, choose distinct client names.
Give each forwarder in a namespace its own loopback `listen` address.
DNS access grants no connection to the addresses in the answers.

For a program that queries DNS directly, omit `forward` and use
`config.idr.pdns-recursor-client.checkout.host` and `.port`. The host is
`<resolverId>.mesh`. Retry another ready address on failure and resolve
the name again when its TTL expires.

### Private zones

Use [PowerDNS YAML settings](https://doc.powerdns.com/recursor/yamlsettings.html)
as Nix attributes under `settings`. For example, send queries for an
unsigned internal zone to its authoritative servers. The routes above
already cover both destinations.

```nix
# In the resolver role
system.services.resolver.idr.pdns-recursor.settings = {
  recursor.forward_zones = [{
    zone = "lab.example.com.";
    forwarders = ["10.20.0.53" "10.20.0.54"];
  }];
  dnssec.negative_trustanchors = [{
    name = "lab.example.com.";
    reason = "Private unsigned zone without a public delegation";
  }];
};
```

The negative trust anchor exempts only this suffix from [DNSSEC
validation](https://doc.powerdns.com/recursor/dnssec.html). For a
signed internal zone without a public chain of trust, use its DS records
in `dnssec.trustanchors` instead. Keep the root trust anchors for public
names. For IPv6 with a port use `"[fd00::53]:5300"` and allow both
protocols to that port.

### A standalone forwarder

Without a mesh ID, place the service in a [private namespace](../network/README.md#place-a-service).
Here the recursor sends every query to one of two upstream recursive
resolvers. The `jobs` namespace uses the cache through IDR's
[DNS forwarding](../network/README.md#resolve-names).

```nix
# In a role on the worker machine
idr.network.namespaces = {
  cache = {};
  jobs.dns = {
    upstream = "cache";
    nameservers = ["::1"];
  };
};
system.services.worker.idr.network.join = "jobs";
system.services.cache = let
  servers = ["192.0.2.53" "192.0.2.54"];
  route = proto: {
    inherit proto;
    port = 53;
    destinations = map (ip: "${ip}/32") servers;
  };
in {
  imports = [top.inputs.idr.modules.service.pdns-recursor];
  idr.network = {
    join = "cache";
    links.physical.routes = top.idr-lib.uplinkRoutes {
      udp = route "udp";
      tcp = route "tcp";
    };
  };
  idr.pdns-recursor.settings.recursor = {
    hint_file = "no";
    forward_zones_recurse = [{zone = "."; forwarders = servers;}];
  };
};
```

For encrypted DNS on a LAN, put [dnsdist](../dnsdist/README.md) in
front of the recursor and publish the gateway's TLS and HTTPS listeners.

To serve plain DNS on a LAN, grant the same client subnet in PowerDNS and on
both [published ports](../network/README.md#publish-ports). Keep
loopback for local callers. Setting `incoming.allow_from` yourself
replaces the default ACL, including any mesh client prefixes.

```nix
# In the standalone role
system.services.cache = let
  sources = ["10.24.0.0/16"];
in {
  idr.pdns-recursor.settings.incoming.allow_from = ["127.0.0.1" "::1"] ++ sources;
  idr.network.links.physical.publish = {
    udp = {proto = "udp"; port = 53; inherit sources;};
    tcp = {proto = "tcp"; port = 53; inherit sources;};
  };
};
```

### Operation

To add or replace a resolver, enable the same role on another machine.
Check its readiness before retiring an old instance. For LAN clients,
advertise the new address and wait for clients to switch. The cache
starts empty on each restart. Install `pkgs.pdns-recursor` to query
the running service as root with [rec_control](https://doc.powerdns.com/recursor/manpages/rec_control.1.html).

```sh
rec_control --socket-dir=/run/pdns-recursor-resolver ping
```

IDR reloads changes to forwarding zones and incoming access lists in
place. Other settings restart the service. With [rolling restarts](../mesh/README.md#health-checks-and-rolling-restarts)
enabled, replicas restart in turn. A single resolver stops answering
briefly. [Mesh PSKs](../../docs/mesh-operations.md#rotate-a-psk) rotate
independently.

For TSIG transfers, use `generate.random = {bytes = 32; encoding = "base64";};`
and `rotate = null;`. Authorize the new key under a second name on every
primary, then switch the recursors. Retire the old name once every replica
has transferred the zone with the new key.

To manage zones through the local API, give each instance its own
[persistent data directory](../systemd/README.md#data-directories-of-modular-services)
and use a [generated key](../secrets/README.md#generate-a-sops-value).

```nix
# In the resolver role on machines with /persist
system.services.resolver = {
  idr.dataDirs.default = {path = "/persist/resolver"; requiredMount = "/persist";};
  idr.pdns-recursor.settings.webservice = {
    webserver = true;
    api_dir = "/var/lib/pdns-recursor-resolver";
    api_key = {
      sopsFile = ./resolver.enc.json;
      key = "api_key";
      generate.password = {};
    };
  };
};
```

The web service listens on loopback. Have local clients reread the key
on rotation and retry after the restart. Apply API changes to every
replica. Preserve the data directory on replacement if you use the API
for writes, `nod.tracking` or `nod.unique_response_tracking`.

With [monitoring](../../docs/monitoring.md) enabled, the collector
scrapes the loopback web service. Alerts cover slow and failed queries,
DNSSEC errors, capacity drops, cache pressure and sustained CPU use per
thread. Setting `webservice.listen` or `webservice.password` disables
the automatic scrape.
