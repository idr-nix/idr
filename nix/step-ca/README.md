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
rotates with `idr-update-certs`.

```nix
# nix/role/ca/flake-module.nix
top: {config, lib, ...}: let
  inherit (lib.importJSON ./meta.json) id;
in {
  flake.modules.nixos.role-ca = lib.modules.importApply ./nixos-module.nix top;
  idr.secrets = {
    "root-${id}" = {
      sopsFile = ./root.enc.json;
      generate.ca.commonName = "Example Root";
      rotate = null;
    };
    "signer-${id}" = {
      sopsFile = ./intermediate.enc.json;
      generate.ca = {
        commonName = "Example Intermediate";
        issuer = config.idr.secrets."root-${id}";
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
  inherit (lib.importJSON ./meta.json) id;
  cfg = config.idr.roles."ca-${id}";
  s = top.config.idr.secrets;
in {
  # ... role options
  config = lib.mkIf cfg.enable {
    system.services.ca = {config, ...}: let
      pg = config.idr.postgresql-client.ca;
    in {
      imports = [
        top.inputs.idr.modules.service.step-ca
        top.self.nixosConfigurations.db-1.config.system.services.database.idr.postgresql.clients.ca.module
      ];
      idr.mesh.id = "5c5c5c5c5c5c";
      idr.mesh.rolling.enable = true;
      idr.step-ca = {
        rootCertificate = s."root-${id}".certificate.caCert;
        key = s."signer-${id}";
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
serve. A single instance then leaves the mesh's names for about 14 seconds.
With `authority.enableAdmin`, restart the service after you add the first
or delete the last SCEP provisioner through the admin API: the plain
listener opens and closes only at a start.

After `idr-update-certs` replaces the intermediate, deploy once. The machines
can follow in any order. step-ca signs with the new intermediate after a
reload, and the certificates that it issued before stay valid.

Peers reach the authority at `ca.example.com` with
`idr.mesh.peers.<id>.names`, and trust `s."root-${id}".certificate.caBundle`, as its clients check
step-ca's own certificate against it.

### A single instance

For a new single instance, omit the PostgreSQL client and `settings.db` to
keep accounts and issuance records in Badger on persistent storage. Outside
the mesh, omit `idr.mesh.id` or keep it with `idr.mesh.enable = false`.
Join the authority and its local clients to a private namespace.

```nix
config = lib.mkIf cfg.enable {
  idr.network.namespaces.signing = {};
  system.services.ca = {
    imports = [top.inputs.idr.modules.service.step-ca];
    idr.network.join = "signing";
    idr.dataDirs.default.path = "/persist/ca";
    idr.step-ca = {
      rootCertificate = s."root-${id}".certificate.caCert;
      key = s."signer-${id}";
      settings.dnsNames = ["localhost"];
      settings.authority.provisioners = [{type = "ACME"; name = "acme";}];
    };
  };
};
```

Clients there trust `s."root-${id}".certificate.caBundle` and reach
`https://localhost:9000`. The Envoy ingress below requires the mesh.

### People's certificates

An OIDC provisioner issues a certificate after a login at Authelia, for
12 hours here. Its template adds a URI name for each of the person's groups,
`urn:idr:group:<group>`, which Valkey's certificate login takes as the user
name:

```nix
# nix/role/ca/nixos-module.nix, in system.services.ca = {config, ...}: { ... }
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
`idr.mesh.peers."5c5c5c5c5c5c".inbound.https = {proto = "tcp"; port = 443;};`
in `system.services.ingress`.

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
# nix/role/orders/nixos-module.nix
imports = [top.inputs.idr.modules.nixos.certificates];
config = lib.mkIf cfg.enable {
  system.services.orders = {config, ...}: let
    inherit (config.idr.certificates.internal) issue;
  in {
    imports = [top.inputs.idr.modules.service.certificates];
    idr.mesh.id = "0d0d0d0d0d0d";
    idr.certificates.internal = {
      id = "5c5c5c5c5c5c";
      psk = {sopsFile = ./ca-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      rootCertificate = top.config.idr.secrets."root-<id>".certificate.caBundle;
      issue = {
        https.domains = ["0d0d0d0d0d0d.mesh" "orders.example.com"];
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
# nix/role/ca/nixos-module.nix, in system.services.ca
imports = [
  top.self.nixosConfigurations.alpha.config.system.services.orders.idr.certificates.internal.module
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
# nix/role/ca/nixos-module.nix, in system.services.ca
idr.step-ca.allowed."0d0d0d0d0d0d" = {
  commonNames = ["orders"];
  organizations = ["readers"];
  domains = ["0d0d0d0d0d0d.mesh" "*.example.com"];
};
```

### Other ACME clients

An ACME provisioner of your own in `settings` validates the names that a client
asks for at the client itself. On the mesh, step-ca resolves them by the `names`
of its peers. Any ACME client works, as `step ca certificate`, Caddy or lego, and gets
any name that resolves to it. Each side lets the other in: step-ca on its own
port, the client on port 80, where step-ca asks for the proof:

```nix
# nix/role/app/nixos-module.nix, in system.services.app
idr.mesh.id = "a9a9a9a9a9a9";
idr.mesh.peers."5c5c5c5c5c5c" = {
  psk = {sopsFile = ./ca-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  names = ["ca.example.com"];
  inbound.challenge = {proto = "tcp"; port = 80;};
};

# nix/role/ca/nixos-module.nix, in system.services.ca
imports = [
  top.self.nixosConfigurations.alpha.config.system.services.app.idr.mesh.peers."5c5c5c5c5c5c".module
];
idr.mesh.peers."a9a9a9a9a9a9" = {
  names = ["app.example.com"];
  inbound.acme = {proto = "tcp"; port = 9000;};
};
```

A certificate that `idr-update-certs` keeps in SOPS comes from step-ca with
[`acmeServer`](../idr/certs/README.md#issue-and-update). For its DNS
challenge step-ca looks up the public record itself, which needs
`idr.network.dns.upstream = "physical";` in `system.services.ca`. The
provisioner of the [first example](#an-authority) issues 90-day certificates
for the updater's 30-day renewal interval. Use a separate provisioner for
clients that renew short-lived certificates.

### Through an ingress

People outside the mesh reach step-ca through an
[ingress](../envoy/README.md#gateways) that passes the TLS of `dnsNames`
through on its `https` listener:

```nix
# nix/role/ca/nixos-module.nix, in system.services.ca
idr.envoy.gateways.public = {
  id = "b2b2b2b2b2b2";
  psk = {sopsFile = ./ingress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
};
idr.step-ca.gateways = ["public"];
```

The ingress imports the gateway's module, as for any application.
