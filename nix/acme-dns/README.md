## acme-dns

Give the job that runs [`idr-update-certs`](../idr/certs/README.md)
access to one DNS challenge name. A CNAME delegates
`_acme-challenge.app.example.com` to an [acme-dns](https://github.com/acme-dns/acme-dns)
registration. The job can update that registration's TXT answers without
a token for the parent zone. The registration can authorize certificates
for both `app.example.com` and `*.app.example.com`.

### Serve the challenge zone

In this example the parent zone delegates `validation.example.com` to
`ns.example.com`, which points at the challenge server. Publish only
UDP and TCP port 53 on its public address. Registration and updates use
a private API over the mesh. The roles declare the mesh IDs of the server
and of the issuing job in their [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/challenge/flake-module.nix
idr.meta.roles.challenge.validationId = "acde00000001";

# nix/role/issuer/flake-module.nix
idr.meta.roles.issuer.issuerId = "acde00000002";
```

```nix
# In the challenge role on dns1
system.services."validation-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.acme-dns];
  idr.mesh.id = meta.validationId;
  idr.dataDirs.default = {path = "/p1/validation-${meta.id}"; requiredMount = true;};
  idr.network.links.physical.publish = lib.genAttrs ["udp" "tcp"] (proto: {
    inherit proto;
    port = 53;
    sources = top.idr-lib.allNetworks;
  });
  idr.acme-dns = {
    settings = {
      general = {
        domain = "validation.example.com";
        nsname = "ns.example.com";
        nsadmin = "ops.example.com";
      };
      api.disable_registration = false;
    };
    clients.issuer = {
      meshId = top.self.idr.meta.roles.issuer.issuerId;
      psk = {sopsFile = ./issuer-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
    };
  };
};

# In the dns service, which serves example.com with PowerDNS
idr.pdns.provision.zones."example.com.".rrsets = {
  "validation.example.com.".NS.records = ["ns.example.com."];
  "ns.example.com.".A.records = ["192.0.2.53"];
};
```

Use the server's `config.cfg` sections under `settings`. Give names in
`general` without trailing dots. By default the server publishes an NS for
`nsname`. For several nameservers set `general.records` to all the NS
records in zone file syntax. Check the delegation with
`dig +trace validation.example.com SOA`.
To run without `CAP_NET_BIND_SERVICE`, set `general.listen = ":1053"`
and `targetPort = 1053` on both publications. Clients still use port 53.

### Register a name and issue a certificate

Run the updater in a trusted checkout on the issuer. Protect its state
directory and preserve the account file between CI runs. Use a separate
file for each independently issued certificate so parallel jobs cannot
overwrite each other's registrations. Give the issuer the mesh peer
grant and access to the ACME authority through its usual egress gateway.

```nix
# In the issuer role
system.services."issuer-${meta.id}" = {config, ...}: {
  imports = [
    top.self.nixosConfigurations.dns1.config.system.services."validation-${top.self.idr.meta.roles.challenge.id}".idr.acme-dns.clients.issuer.module
  ];
  idr.mesh.id = meta.issuerId;
  systemd.service.environment = {
    ACME_DNS_API_BASE = config.idr.acme-dns-client.issuer.url;
    APP_DNS_ACCOUNTS = "/srv/issuer-${meta.id}/app-dns.json";
    APP_DNS_NO_CNAME = "true";
  };
  # ... the issuer process
};
```

```nix
# nix/role/app/flake-module.nix
top: {lib, ...}: let
  meta = top.self.idr.meta.roles.app;
in {
  # ... generated metadata and module

  idr.secrets."app-${meta.id}" = {
    sopsFile = ./certs.enc.json;
    generate.acme = {
      email = "ops@example.com";
      domains = ["app.example.com" "*.app.example.com"];
      legoFlags = ["--dns" "acme-dns"];
      envRename.ACME_DNS_STORAGE_PATH = "APP_DNS_ACCOUNTS";
      envRename.LEGO_DISABLE_CNAME_SUPPORT = "APP_DNS_NO_CNAME";
    };
  };
}
```

Lego already knows which registration to update from its account file.
Disable its CNAME lookup for this provider. Looking up a CNAME at the
target can cache an NXDOMAIN response that hides the new TXT answer from
a CA using the same resolver. The CA still follows the public CNAME.

The first `idr-update-certs "app-<role-id>"` registers the name, saves
[Lego's account file](https://go-acme.github.io/lego/dns/acmedns/) and
stops to request the CNAME. Copy only the public `subdomain` label from
the target into the challenge role. Disable registration again once all
issuers have their accounts.

```nix
# In the validation service, alongside settings.general and clients
idr.acme-dns = {
  settings.api.disable_registration = true;
  delegations."app.example.com" = {
    subdomain = "b47b59ba-1c9a-46df-8f16-f86704632ce7";
    ttl = 300;
  };
};

# In the dns service
idr.pdns.provision.zones."example.com.".imports = [
  top.self.nixosConfigurations.dns1.config.system.services."validation-${top.self.idr.meta.roles.challenge.id}".idr.dns.records."app.example.com"
];
```

Deploy the roles together. Once the CNAME resolves to the registered
name, run `idr-update-certs "app-<role-id>"` again, commit the encrypted
certificate and deploy its consumers. Later renewals use the same account.

### Operation

The default SQLite database holds the registrations and TXT values.
Back up the state directory and the issuer's private account file. To
replace the server, preserve both and update the nameserver addresses.
For several servers use the same PostgreSQL database and zone settings.
Omit `idr.dataDirs.default` for PostgreSQL. Switching from SQLite does
not copy the registrations or TXT values. Migrate them before switching,
or register new names and update the parent CNAMEs.
An [IDR PostgreSQL client](../postgresql/README.md#a-database-for-an-application)
supplies a loopback endpoint. The mesh encrypts traffic between machines.

```nix
# In the validation service, written as {config, ...}: { ... }
imports = [
  top.inputs.idr.modules.service.acme-dns
  top.self.nixosConfigurations.db1.config.system.services."db-${top.self.idr.meta.roles.db.id}".idr.postgresql.clients.validation.module
];
idr.acme-dns.settings.database = {
  engine = "postgres";
  connection = config.idr.postgresql-client.validation.url + "?sslmode=disable";
};
```

For an external login, give the password alone as a
[secret](../secrets/README.md#secrets-in-module-options) in `databasePassword`.
Startup checks the connection with libpq before acme-dns creates its
tables. In a keyword connection string, pass PostgreSQL session parameters
through `options`, for example `options='-c search_path=validation'`.
Change to another working login on every server before retiring the old one.

Outside the mesh, omit `clients` and join a
[private namespace](../network/README.md#place-a-service) with the issuer.
The API then listens on `127.0.0.1:8080`. For HTTPS, set
`settings.api.tls = "cert"` and supply `tls_cert_fullchain` and
`tls_cert_privkey` from a pre-issued certificate. Servers restart when
their settings or secrets change. Monitor update refusals and database
errors in the service journal.

To rotate an account, enable registration again and point
`APP_DNS_ACCOUNTS` at a new private file. Use a fresh `LEGO_PATH` for
this certificate so the CA requests a new challenge. Run
`idr-update-certs --force "app-<role-id>"` to register the replacement.
Keep the old registration and certificate. Set the new subdomain, close
registration and replace the additive import in the DNS role with an
[authoritative record set](../pdns/README.md#record-ownership).

```nix
# In the let of the dns role
record = top.self.nixosConfigurations.dns1.config.system.services."validation-${top.self.idr.meta.roles.challenge.id}".idr.dns.records."app.example.com";

# In the dns service, in place of the import
idr.pdns.provision.zones."example.com.".rrsets.${record.name}.CNAME = {
  inherit (record) ttl records;
  mode = "authoritative";
};
```

Wait for the previous TTL to expire and verify the new target before
running the same command again. To retire a delegation, remove its
import and set its CNAME to `{mode = "retire";}`. Verify removal before
discarding the account file.
