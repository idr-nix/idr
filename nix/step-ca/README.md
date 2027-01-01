## step-ca

[step-ca](https://smallstep.com/docs/step-ca/) is a private certificate
authority. It issues people short-lived client certificates after login at the
[identity provider](../authelia/README.md), with their groups in them, and
services their certificates by ACME, in place of Let's Encrypt.

### An authority

Give step-ca a [generated intermediate](../idr/certs/README.md#certificate-authorities).
Keep the signing root in a separate file for the issuing operators. Pin
that root with `rotate = null` for clients that bootstrap once by
fingerprint. Keep the root pinned when step-ca signs directly with it. The intermediate
rotates with `idr-update-certs`. The role declares the authority's mesh ID in
its [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/ca/flake-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.ca;
in {
  # ... generated metadata and module
  idr.meta.roles.ca.caId = "5c5c5c5c5c5c";
  idr.secrets = {
    "root-${meta.id}" = {
      sopsFile = ./root.enc.json;
      generate.ca.commonName = "Example Root";
      rotate = null;
    };
    "signer-${meta.id}" = {
      sopsFile = ./intermediate.enc.json;
      generate.ca = {
        commonName = "Example Intermediate";
        issuer = config.idr.secrets."root-${meta.id}";
      };
    };
  };
}
```

Enable the same role on three machines in the [mesh](../mesh/README.md).
Give the authority a [PostgreSQL client](../postgresql/README.md#a-database-for-an-application)
named `ca` with the authority's mesh ID. All replicas use that database.

```nix
# nix/role/ca/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.ca;
  cfg = config.idr.roles.${meta.name};
  s = top.config.idr.secrets;
in {
  # ... role options
  config = lib.mkIf cfg.enable {
    system.services."ca-${meta.id}" = {config, ...}: let
      pg = config.idr.postgresql-client.ca;
    in {
      imports = [
        top.inputs.idr.modules.service.step-ca
        top.self.nixosConfigurations.db-1.config.system.services."db-${top.self.idr.meta.roles.database.id}".idr.postgresql.clients.ca.module
      ];
      idr.mesh.id = meta.caId;
      idr.mesh.rolling.enable = true;
      idr.step-ca = {
        rootCertificate = s."root-${meta.id}".certificate.caCert;
        key = s."signer-${meta.id}";
        settings = {
          dnsNames = ["ca.example.com"];
          db = {
            type = "postgresql";
            dataSource = "${pg.url}?sslmode=disable";
            inherit (pg) database;
          };
          authority.provisioners = [{
            type = "ACME";
            name = "acme";
            claims = {defaultTLSCertDuration = "2160h"; maxTLSCertDuration = "2160h";};
          }];
        };
      };
    };
  };
}
```

Omit `certificate` to use the chain issued with the signing key. For an
externally issued intermediate, give its PEM file as `certificate` and
supply the matching `key` and, if encrypted, `password` as secrets. Change
all three together. Before replacing a root, distribute the new trust to
all clients and retain the old root through the last certificate step-ca
issued under it.

`settings` is step-ca's `ca.json`. A secret can stand for any value in it.
The module sets the certificates, the key and the address, port 9000 by
default. For a shared database, use PostgreSQL or MySQL in `settings.db`.
When `dataSource` uses an IDR PostgreSQL client's `url`, step-ca waits for a
successful query before starting. A deployment that changes
`settings` or the key applies it with a reload. A restart applies a change
of the key's password, of `port`, of `db` including its secrets, of
`metricsAddress`, and of the plain listener at `insecureAddress`, which
runs only while `crl.enabled` or a SCEP provisioner gives it something to
serve. With metrics enabled, adding or removing `settings.ssh` also
changes the default package and restarts step-ca. A single instance
then leaves the mesh's names for about 14 seconds.
With `authority.enableAdmin`, restart the service after you add the first
or delete the last SCEP provisioner through the admin API: the plain
listener opens and closes only at a start.

After `idr-update-certs` replaces the intermediate, deploy once. The machines
can follow in any order. step-ca signs with the new intermediate after a
reload, and the certificates that it issued before stay valid.

Peers reach the authority at `ca.example.com` with
`idr.mesh.peers.<id>.names`, and trust the root's `certificate.caBundle`, as
[below](#services-certificates): its clients check step-ca's own certificate
against it.

### A single instance

For a new single instance, omit the PostgreSQL client and `settings.db` to
keep accounts and issuance records in Badger on persistent storage. Outside
the mesh, omit `idr.mesh.id` or keep it with `idr.mesh.enable = false`.
Join the authority and its local clients to a private namespace.

```nix
# nix/role/ca/nixos-module.nix, in place of its config above
config = lib.mkIf cfg.enable {
  idr.network.namespaces."signing-${meta.id}" = {};
  system.services."ca-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.step-ca];
    idr.network.join = "signing-${meta.id}";
    idr.dataDirs.default.path = "/persist/ca-${meta.id}";
    idr.step-ca = {
      rootCertificate = s."root-${meta.id}".certificate.caCert;
      key = s."signer-${meta.id}";
      settings.dnsNames = ["localhost"];
      settings.authority.provisioners = [{type = "ACME"; name = "acme";}];
    };
  };
};
```

Clients there trust the root's `certificate.caBundle` and reach
`https://localhost:9000`. The Envoy ingress below requires the mesh.

### People's certificates

An OIDC provisioner issues a certificate after a login at Authelia, for
12 hours here. Its template adds a URI name for each of the person's groups,
`urn:idr:group:<group>`, which Valkey's certificate login takes as the user
name:

```nix
# nix/role/ca/nixos-module.nix, in the ca service, with any other provisioners in the same list
idr.step-ca.settings.authority.provisioners = [{
  type = "OIDC";
  name = "people";
  clientID = "step";
  configurationEndpoint = "https://auth.example.com/.well-known/openid-configuration";
  listenAddress = "127.0.0.1:10000";
  claims = {defaultTLSCertDuration = "12h"; maxTLSCertDuration = "12h"; disableRenewal = true;};
  options.x509.template = ''
    {{- $sans := .SANs }}
    {{- range .Token.groups }}{{ $sans = append $sans (dict "type" "uri" "value" (printf "urn:idr:group:%s" .)) }}{{ end }}
    {"subject": {{ toJson .Subject }}, "sans": {{ toJson $sans }}, "keyUsage": ["digitalSignature"], "extKeyUsage": ["clientAuth"]}
  '';
}];
# The provider's keys, behind the ingress below. `config` is the service's.
idr.mesh.peers.${config.idr.envoy.gateways.public.id}.names = ["auth.example.com"];
```

Authelia's client is public and puts the email address and the groups in the
ID token:

```nix
# nix/role/auth/nixos-module.nix, in idr.authelia.settings.identity_providers.oidc
clients = [{
  client_id = "step";
  client_name = "step-ca";
  public = true;
  redirect_uris = ["http://127.0.0.1:10000"];
  scopes = ["openid" "email" "groups"];
  claims_policy = "step";
}];
claims_policies.step.id_token = ["email" "groups"];
```

The ingress lets step-ca reach its HTTPS port, for the provider's keys, with
`idr.mesh.peers.${top.self.idr.meta.roles.ca.caId}.inbound.https = {proto = "tcp"; port = 443;};`
in the `ingress` service.

A person trusts the root once, then logs in in the browser for each
certificate, here through the [ingress](#through-an-ingress):

```console
$ step ca bootstrap --ca-url https://ca.example.com --fingerprint <SHA-256 of the root certificate>
$ step ca certificate alice@example.com alice.crt alice.key --provisioner people
```

The certificate expires on its own; removing someone from a group stops the
next one. Without `disableRenewal`, a person could renew it without a login.

### Services' certificates

A mesh service declares the certificates that it needs. It gets them from step-ca
while it runs, and the next ones when a third of their life has passed:

```nix
# nix/role/orders/flake-module.nix
idr.meta.roles.orders.ordersId = "0d0d0d0d0d0d";

# nix/role/orders/nixos-module.nix. Here orders is the path of the program.
imports = [top.inputs.idr.modules.nixos.certificates];
config = lib.mkIf cfg.enable {
  system.services."orders-${meta.id}" = {config, ...}: let
    inherit (config.idr.certificates.internal) issue;
  in {
    imports = [top.inputs.idr.modules.service.certificates];
    idr.mesh.id = meta.ordersId;
    idr.certificates.internal = {
      id = top.self.idr.meta.roles.ca.caId;
      psk = {sopsFile = ./ca-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      rootCertificate = top.config.idr.secrets."root-${top.self.idr.meta.roles.ca.id}".certificate.caBundle;
      issue = {
        https.domains = ["${meta.ordersId}.mesh" "orders.example.com"];
        reports.client = {commonName = "orders"; organizations = ["readers"];};
      };
    };
    process.argv = [orders "--cert" issue.https.cert.path "--key" issue.https.certKey.path];
    systemd.service.serviceConfig.SupplementaryGroups = [issue.https.cert.group];
    idr.secrets-used = [issue.https.cert issue.https.certKey];
    idr.secrets-restarts = [issue.https.cert.restartTarget];
  };
};
```

step-ca imports the service's module, which declares the peer and what it may
get. Import it on every machine that runs step-ca:

```nix
# nix/role/ca/nixos-module.nix, in the ca service
imports = [
  top.self.nixosConfigurations.alpha.config.system.services."orders-${top.self.idr.meta.roles.orders.id}".idr.certificates.internal.module
];
```

step-ca issues each certificate to this service alone and with exactly these
names, as it checks the mesh address of who asks. The files `cert`, `certKey`
and `certPem` are [secrets](../secrets/README.md) like any other, with a
`path`, a `group` and targets. An option that takes a certificate takes
`issue.<name>` itself. A service that reads the files only at its start is
restarted for new ones, as here. One that reads them again needs no
`secrets-restarts`.

Certificates are valid for `validDays`, by default 30, and stay on the machine.
step-ca can be down for the rest of that time before a service notices. Several
instances of step-ca need no shared database for these certificates, only the same
intermediate.

List the files a program reads in its `idr.secrets-used`, also when another
service in the same network requests them. Deploy step-ca and a service
started by `multi-user.target` in any order. If a file is missing, the
deployment can finish and the program starts by itself when its files
arrive. A job that a deployment runs explicitly still needs its files by
its own deadline. With [telemetry](../telemetry/README.md), an alert names
a requested certificate that is still missing after 15 minutes.

`idr.step-ca.allowed` limits what a service can declare, for one that others
maintain:

```nix
# nix/role/ca/nixos-module.nix, in the ca service
idr.step-ca.allowed.${top.self.idr.meta.roles.orders.ordersId} = {
  commonNames = ["orders"];
  organizations = ["readers"];
  domains = ["${top.self.idr.meta.roles.orders.ordersId}.mesh" "*.example.com"];
};
```

### Other ACME clients

An ACME provisioner of your own in `settings` validates the names that a client
asks for at the client itself. On the mesh, step-ca resolves them by the `names`
of its peers. Any ACME client works, as `step ca certificate`, Caddy or lego, and gets
any name that resolves to it. Each side lets the other in: step-ca on its own
port, the client on port 80, where step-ca asks for the proof:

```nix
# nix/role/app/flake-module.nix
idr.meta.roles.app.appId = "a9a9a9a9a9a9";

# nix/role/app/nixos-module.nix, in the app service
idr.mesh.id = meta.appId;
idr.mesh.peers.${top.self.idr.meta.roles.ca.caId} = {
  psk = {sopsFile = ./ca-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  names = ["ca.example.com"];
  inbound.challenge = {proto = "tcp"; port = 80;};
};

# nix/role/ca/nixos-module.nix, in the ca service
imports = [
  top.self.nixosConfigurations.alpha.config.system.services."app-${top.self.idr.meta.roles.app.id}".idr.mesh.peers.${meta.caId}.module
];
idr.mesh.peers.${top.self.idr.meta.roles.app.appId} = {
  names = ["app.example.com"];
  inbound.acme = {proto = "tcp"; port = 9000;};
};
```

A certificate that `idr-update-certs` keeps in SOPS comes from step-ca with
[`acmeServer`](../idr/certs/README.md#issue-and-update). For its DNS
challenge step-ca looks up the public record itself, which needs
`idr.network.dns.upstream = "physical";` in the `ca` service. The
provisioner of the [first example](#an-authority) issues 90-day certificates
for the updater's 30-day renewal interval. Use a separate provisioner for
clients that renew short-lived certificates.

### Monitoring

With a [telemetry collector](../telemetry/README.md), step-ca serves
metrics on loopback by default. The [default alerts](../telemetry/README.md#alerts)
in [Mimir](../mimir/README.md#rules-and-alerts) name the authority and
machine. `IdrStepCaDown` reports five minutes of failed scrapes.

The `idr-step-ca-operations` group checks each provisioner separately.
For each operation below, Mimir checks for at least three failures
in the last ten minutes and a failure rate over 10%. Both conditions
must hold for 15 minutes. Counting starts with the first reading of
each counter.

| Operation | X.509 | SSH |
|---|---|---|
| Signing | `IdrStepCaX509SigningFailing` | `IdrStepCaSshSigningFailing` |
| Renewal | `IdrStepCaX509RenewalFailing` | `IdrStepCaSshRenewalFailing` |
| Rekeying | `IdrStepCaX509RekeyFailing` | `IdrStepCaSshRekeyFailing` |

If you override `idr.step-ca.package`, check that refused SSH requests
appear in the operation counters with `success="false"`.

IDR services request a new certificate through ACME each time, so
their replacements count as signing. A service that still holds a
valid certificate retries hourly. This alone is too infrequent for
these alerts. On the service's machine, `IdrSecretCertificateExpiring`
reports a certificate with less than a third of its lifetime left,
capped at 30 days.

Only attempts that reach the operation count. A policy can refuse
renewal before step-ca reports the provisioner. These failures appear
together under `(unknown)`. For the example above, check
`journalctl -u ca-<role-id>`. Leave `provisioner`, `exported_provisioner` and
`exported_success` free in telemetry labels.

`IdrStepCaKmsFailing` checks the signing keys of each instance across
all provisioners. It uses the same count and wait without a minimum
failure rate. Check access to the key or key management service.

### Through an ingress

People outside the mesh reach step-ca through an
[ingress](../envoy/README.md#gateways) that passes the TLS of `dnsNames`
through on its `https` listener:

```nix
# nix/role/ca/nixos-module.nix, in the ca service
idr.envoy.gateways.public = {
  id = top.self.idr.meta.roles.ingress.ingressId;
  psk = {sopsFile = ./ingress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
};
idr.step-ca.gateways = ["public"];
```

The ingress imports the gateway's module, as for any application.
