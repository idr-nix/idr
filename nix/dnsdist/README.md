## dnsdist

Serve [DNS over TLS](https://www.dnsdist.org/guides/dns-over-tls.html)
and [DNS over HTTPS](https://www.dnsdist.org/guides/dns-over-https.html)
to clients outside the mesh. The gateway forwards queries to a
[PowerDNS Recursor](../pdns-recursor/README.md) on the mesh or in the
same private namespace.

### Serve a LAN through mesh recursors

Point `dns.example.com` at the gateway's LAN address. In the gateway's
role, `edge`, [issue a certificate](../idr/certs/README.md#issue-and-update)
for that name as `tls-<role-id>`. Use a certificate authority the clients
trust. Declare the gateway's mesh ID in the role's
[metadata](../../docs/mk-role.md#role-metadata) and add a client grant to the
[resolver role](../pdns-recursor/README.md#dns-for-mesh-workloads).
Generate the peer key in a separate SOPS file accessible to both roles.

```nix
# nix/role/edge/flake-module.nix
idr.meta.roles.edge.edgeId = "d05000000003";
```

```nix
# In the resolver service on dns1 and its replicas
idr.pdns-recursor.clients.edge = {
  meshId = top.self.idr.meta.roles.edge.edgeId;
  psk = {sopsFile = ./edge.enc.json; key = "psk"; generate.wireguard.psk = true;};
};

# In the edge role
system.services."edge-${meta.id}" = {config, ...}: let
  sources = ["10.24.0.0/16"];
  tls = {
    certificates = [{
      certificate = config.idr.secrets.chain;
      key = config.idr.secrets.key;
    }];
  };
in {
  imports = [
    top.inputs.idr.modules.service.dnsdist
    top.self.nixosConfigurations.dns1.config.system.services."resolver-${top.self.idr.meta.roles.resolver.id}".idr.pdns-recursor.clients.edge.module
  ];
  idr.pdns-recursor-client.edge.forward = ["."];
  idr.secrets.key = top.config.idr.secrets."tls-${meta.id}";
  idr.secrets.chain.chainOf = config.idr.secrets.key;
  idr.dnsdist.settings = {
    acl = sources;
    binds = [
      {protocol = "DoT"; listen_address = "0.0.0.0:8853"; inherit tls;}
      {protocol = "DoH"; listen_address = "0.0.0.0:8443"; inherit tls;}
    ];
    backends = [{
      protocol = "Do53";
      address = "${config.idr.pdns-recursor-client.edge.listen}:53";
    }];
  };
  idr.network.links.physical.publish = {
    dot = {proto = "tcp"; port = 853; targetPort = 8853; inherit sources;};
    doh = {proto = "tcp"; port = 443; targetPort = 8443; inherit sources;};
  };
};
```

Use the same client subnets in `acl` and on the
[published ports](../network/README.md#publish-ports). By default the
ACL permits only loopback and IDR publishes no ports. Using
`targetPort` lets dnsdist run without any capabilities. For IPv6, add
`additional_addresses = ["[::]:8853"];` to the DoT bind and
`additional_addresses = ["[::]:8443"];` to the DoH bind, then add the
IPv6 networks to `sources`.

Configure clients with the TLS hostname `dns.example.com` on port 853
or the HTTPS URL `https://dns.example.com/dns-query`. Both protocols
default to TLS 1.2 or later.

The client module supplies the gateway's mesh ID and the loopback
forwarder follows the ready resolver addresses. The gateway
needs no uplink route to external nameservers. For a resolver serving
only private zones, set `health_checks.qname` on the backend to a name
the resolver can answer, such as `"api.corp.example."`.

### Forward locally

With the [standalone resolver](../pdns-recursor/README.md#a-standalone-forwarder)
in the `cache-<role-id>` namespace of the `worker` role, omit the mesh
grant and forwarder. Keep the certificate, ACL, listeners and publications
above, and replace the imports and backends as follows.

```nix
# In the edge service, in place of its imports and backends
imports = [top.inputs.idr.modules.service.dnsdist];
idr.network.join = "cache-${top.self.idr.meta.roles.worker.id}";
idr.dnsdist.settings.backends = [{protocol = "Do53"; address = "127.0.0.1:53";}];
```

### Operation

Use [dnsdist's YAML settings](https://www.dnsdist.org/reference/yaml-settings.html)
under `idr.dnsdist.settings`. Use `idr.dnsdist.package` to select a compatible
build. After [renewal](../idr/certs/README.md#issue-and-update), deploy the
new chain and key together. The gateway reloads those files in place.
Changes to the settings or to other credentials restart the service.
For redundant gateways, run the same role on another machine and add
its address to DNS when it accepts queries. Withdraw an address before
retiring its gateway and allow cached DNS answers to expire.

With [monitoring](../../docs/monitoring.md), the collector scrapes
`http://127.0.0.1:8083/metrics` and alerts on unavailable backends,
slow or failed answers and high CPU use. The authenticated console
for certificate reloads listens on `127.0.0.1:5199`. When sharing a
namespace, choose distinct loopback ports in `webserver.listen_addresses`
and `console.listen_address`. The automatic scrape stops when
`webserver.stats_require_authentication` is enabled, the default when
setting a web password or API key.
