## PowerDNS Authoritative Server

Run the same DNS role on two or more machines. Each answers queries
for your zones over UDP and TCP. In [native mode](https://doc.powerdns.com/authoritative/modes-of-operation.html#native-replication)
they share a highly available PostgreSQL database. There is no server
list to maintain. The mesh elects one writer for the optional zone
declarations. All servers keep answering while the writer changes.

### Public DNS with PostgreSQL

Give the DNS user a dedicated, empty database. This example uses an
[Envoy egress](../envoy/README.md#gateways) to reach an external database
with a publicly trusted TLS certificate. The egress must be able to
resolve `db.example.net` independently of the zones this role serves.
The role declares its service's mesh ID in its
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/dns/flake-module.nix
idr.meta.roles.dns.dnsId = "aaaaaaaaaaaa";
```

```nix
# In the dns role
system.services."dns-${meta.id}" = {
  imports = [
    top.inputs.idr.modules.service.pdns
    top.inputs.idr.modules.service.envoy-gateways
  ];
  idr.mesh = {
    id = meta.dnsId;
    rolling.enable = true;
  };
  idr.network.links.physical.publish = {
    dns-udp = {proto = "udp"; port = 53; sources = top.idr-lib.allNetworks;};
    dns-tcp = {proto = "tcp"; port = 53; sources = top.idr-lib.allNetworks;};
  };
  idr.envoy.gateways.database = {
    id = top.self.idr.meta.roles.egress.egressId;
    psk = {sopsFile = ./egress.enc.json; key = "psk"; generate.wireguard.psk = true;};
    egress.hosts = ["db.example.net:5432"];
  };
  idr.pdns = {
    settings = {
      launch = "gpgsql";
      gpgsql-host = "db.example.net";
      gpgsql-dbname = "dns";
      gpgsql-user = "dns";
      gpgsql-password = {
        sopsFile = ./dns-db.enc.json;
        key = "password";
        generate.password = {};
        rotate = null;
      };
      gpgsql-extra-connection-parameters =
        "sslmode=verify-full sslrootcert=/etc/ssl/certs/ca-bundle.crt";
      zone-cache-refresh-interval = 30;
    };
    provision.zones."example.com." = {
      nameservers = ["ns1.example.net." "ns2.example.net."];
      rrsets."api.example.com.".A = {
        mode = "authoritative";
        ttl = 300;
        records = ["192.0.2.21" "192.0.2.22"];
      };
      rrsets."example.com.".MX.records = ["10 mx.example.net."];
    };
  };
};

# In the egress service, added to its imports and routes
imports = [
  top.self.nixosConfigurations.dns1.config.system.services."dns-${top.self.idr.meta.roles.dns.id}".idr.envoy.gateways.database.module
];
idr.network = {
  dns.upstream = "physical";
  links.physical.routes = top.idr-lib.uplinkRoutes {
    database = {proto = "tcp"; port = 5432;};
  };
};
```

[Generate the credentials](../secrets/README.md#generate-a-sops-value) and
set the generated password on the external database role before deployment.
For an existing password, omit `generate` and `rotate`.

With an [IDR PostgreSQL client](../postgresql/README.md#a-database-for-an-application),
omit the external database settings and egress. PostgreSQL identifies the
service over the mesh without a database password.

```nix
# In the db service, which runs PostgreSQL
idr.postgresql.clients.dns = {
  meshId = top.self.idr.meta.roles.dns.dnsId;
  psk = {sopsFile = ./dns.enc.json; key = "psk"; generate.wireguard.psk = true;};
};

# In the dns service, alongside the zone declarations
imports = [
  top.inputs.idr.modules.service.pdns
  top.self.nixosConfigurations.db1.config.system.services."db-${top.self.idr.meta.roles.db.id}".idr.postgresql.clients.dns.module
];
idr.pdns.postgresqlClient = "dns";
```

Use [PowerDNS settings](https://doc.powerdns.com/authoritative/settings.html)
under `settings`. Give credentials as [secrets](../secrets/README.md#secrets-in-module-options).
IDR initializes the PostgreSQL or SQLite schema on first use. For a
schema managed elsewhere, set `idr.pdns.initializeSchema = false;`.
Back up the database and apply any [schema migrations](https://doc.powerdns.com/authoritative/upgrading.html)
before upgrading the servers.

### Delegation and membership

Point `ns1.example.net` and `ns2.example.net` at the two machines.
Repeat these queries against each server. Check the `aa` flag and matching
SOA serials before delegating `example.com` at its registrar.

```sh
dig @ns1.example.net example.com SOA +norecurse
dig @ns1.example.net api.example.com A +norecurse +tcp
```

Keep the delegation and the zone's NS records in step. For a nameserver
under the delegated zone itself, such as `ns1.example.com`, also register
its addresses as glue with the parent.

To grow, deploy the same role on another VM, verify its answers, then
add it to the nameservers or route traffic to it. To replace a server,
bring up its replacement first. Remove the retiring name or address from
the delegation and zone, then keep serving until the old TTLs have
elapsed. Keep the shared database.

### Record ownership

Omit `provision` to manage zones yourself. Otherwise, give every replica
the same declarations. IDR applies them at deployment and checks for
drift every `provision.interval` seconds, 300 by default. Allow for the
zone refresh interval, each server's answer cache and resolver TTLs.

Provisioning enables the [PowerDNS API](https://doc.powerdns.com/authoritative/http-api/zone.html)
on loopback and generates a local key. For a key that survives reboot
and follows [scheduled rotation](../../docs/key-rotation.md#generated-secrets),
give the server and provisioner a single generated value.

```nix
# In the dns service
idr.pdns.settings.api-key = {
  sopsFile = ./dns-api.enc.json;
  key = "api_key";
  generate.password = {};
};
```

For an existing hash in `settings.api-key`, give the provisioner the
original key in `provision.apiKey`. Replace the two together.

`nameservers` creates a missing zone with that NS set, the first
nameserver in the SOA and automatic serial increments. Omit it for an
existing zone and check that [SOA-EDIT-API](https://doc.powerdns.com/authoritative/domainmetadata.html#soa-edit-api)
advances the serial. To update the NS set, declare `rrsets."example.com.".NS`.
Use fully qualified names with trailing dots and the API's record syntax.
For TXT, include the quotes in the value, as in `records = ["\"id=checkout\""];`.
A record set groups all values for one name and type.

| Mode | Effect |
|---|---|
| `additive` (default) | Add missing values. Preserve other values and the current TTL, reporting a TTL mismatch. |
| `observe` | Report differences without changing the set. |
| `authoritative` | Replace the whole set and its TTL. Use only where this role owns every value. |
| `retire` | Delete the whole set. Omit `records` and remove the declaration after verifying deletion. |

Removing a declaration leaves the zone and records in place. A change
from one address to another in `additive` mode leaves both addresses.
If the set contains disabled records, resolve those manually before
changing it. Coordinate writes to the same set even when adding values.
Leave temporary ACME challenge records to the certificate issuer.

An application can offer records to the DNS role. The role chooses
which to publish. Entries for the same name and type combine additively
when their TTLs agree.

```nix
# In the checkout service, alongside the application process
imports = [top.inputs.idr.modules.service.dns-records];
idr.dns.records.public = {
  name = "checkout.example.com.";
  type = "CNAME";
  ttl = 300;
  records = ["edge.example.net."];
};

# In the dns service
idr.pdns.provision.zones."example.com.".imports = [
  top.self.nixosConfigurations.app1.config.system.services."checkout-${top.self.idr.meta.roles.checkout.id}".idr.dns.records.public
];
```

### Standalone and secondary servers

One server can use SQLite in a [private namespace](../network/README.md#place-a-service)
without a mesh ID. Keep its database on persistent storage. Add zone
declarations as above or use the secondary configuration below.

```nix
# In the localdns role, on a machine with /persist
idr.network.namespaces."localdns-${meta.id}" = {};
system.services."localdns-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.pdns];
  idr.network.join = "localdns-${meta.id}";
  idr.dataDirs.default = {path = "/persist/localdns-${meta.id}"; requiredMount = "/persist";};
  idr.pdns.settings.launch = "gsqlite3";
};
```

For independence from the shared database, add a [secondary](https://doc.powerdns.com/authoritative/modes-of-operation.html#secondary-operation)
on another machine. It can fetch `example.com` from either server and
serve the last transferred copy during a database outage. Here the
secondary's public address is `192.0.2.54`.

```nix
# In the dns service on both source servers
idr.pdns.settings.allow-axfr-ips = ["192.0.2.54"];

# In the let of the localdns role
primaries = ["192.0.2.53" "192.0.2.55"];
destinations = map (ip: "${ip}/32") primaries;

# In the localdns service on the secondary
idr.network.links.physical.routes = top.idr-lib.uplinkRoutes {
  refresh = {proto = "udp"; port = 53; inherit destinations;};
  transfer = {proto = "tcp"; port = 53; inherit destinations;};
};
idr.pdns = {
  settings.secondary = true;
  settings.gsqlite3-dnssec = true;
  settings.allow-notify-from = primaries;
  provision.zones."example.com." = {
    kind = "Slave";
    inherit primaries;
  };
};
```

This example limits unsigned transfers by IP. For authenticated
transfers configure [TSIG](https://doc.powerdns.com/authoritative/tsig.html).
To rotate a TSIG key, authorize a second key name on every primary.
Once all accept it, switch the secondaries to the new name. Retire
the old key after each secondary has transferred the zone with the new one.
Publish UDP and TCP as in the first example and verify the first transfer
before delegating. The secondary polls according to the SOA refresh interval.
To send NOTIFY, enable [primary operation](https://doc.powerdns.com/authoritative/modes-of-operation.html#primary-operation)
on the source with `settings.primary = true;`, `kind = "Master";` at
zone creation and a UDP route to the secondary.

PowerDNS keeps each zone's kind and transfer sources in its database.
For an existing zone, update them with [pdnsutil](https://doc.powerdns.com/authoritative/manpages/pdnsutil.1.html)
and change the declaration to match.

### Signing and operations

For a new signed zone, enable DNSSEC on the backend and ask PowerDNS
to generate its keys in the database.

```nix
# In the dns role. The role module takes pkgs as an argument.
environment.systemPackages = [pkgs.pdns];

# In the dns service
idr.pdns = {
  settings.gpgsql-dnssec = true;
  provision.zones."example.com.".dnssec = true;
};
```

Existing zones keep their signing state. To manage records in a signed
zone, use live signing and enable [API rectification](https://doc.powerdns.com/authoritative/domainmetadata.html#api-rectify).
Enable `gsqlite3-dnssec` on SQLite servers, including secondaries.
PowerDNS secondaries check signature freshness by default. For secondaries
that check only the serial, choose an [SOA-EDIT policy](https://doc.powerdns.com/authoritative/dnssec/operational.html#soa-edit-ensure-signature-freshness-on-secondaries)
that advances it when signatures renew.

With the service running, export the public DS records as root on a DNS
machine.

```sh
nsenter --target "$(systemctl show -P MainPID dns-<role-id>.service)" --mount --net \
  --setuid=follow --setgid=follow -- pdnsutil --config-dir=/run/pdns-dns-<role-id> zone export-ds example.com.
```

Check DNSKEY and signatures on every server before [publishing DS records](https://doc.powerdns.com/authoritative/dnssec/operational.html#publishing-a-ds)
through the registrar. Preserve the zone data, metadata and signing keys
together. Before switching off signing, withdraw the parent DS and wait
for its old TTL to expire.

PowerDNS reads credentials at startup. With two or more ready replicas
and [rolling restarts](../mesh/README.md#health-checks-and-rolling-restarts)
enabled as above, one server at a time restarts with its provisioner.
The other servers keep answering. A single server stops answering briefly.
[Mesh PSKs](../../docs/mesh-operations.md#rotate-a-psk) rotate independently.

For an external PostgreSQL login, generate a password in a new SOPS
field with `rotate = null`. Give a second login that password and access
to the same tables and sequences. Once it can connect, deploy its
`gpgsql-user` and `gpgsql-password` together. Verify DNS answers from
each replica and successful zone reconciliation before retiring the old login.

With [monitoring](../../docs/monitoring.md), the collector reads `/metrics`
on the loopback listener unless you set `webserver-password`. Alerts cover
dropped queries, SERVFAIL responses, latency and pending transfers.
Alerts for drift and failed or slow provisioning use separate metrics.
