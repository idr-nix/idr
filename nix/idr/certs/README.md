## Certificates

Declare certificates under [`idr.secrets`](../../secrets/README.md) in
the role that owns them. The project can issue one certificate for all
replicas. Give operators [SOPS access](../../../docs/mk-role.md#optional-secrets)
before issuing it. Deploy the encrypted certificate and key so each
machine can start without contacting an issuer.

For a shared declaration in the role's `flake-module.nix`, include the role
ID in its name.

```nix
# nix/role/web/flake-module.nix
top: {lib, ...}: let
  meta = top.self.idr.meta.roles.web;
in {
  # ... generated metadata and module

  idr.secrets."tls-${meta.id}" = {
    sopsFile = ./certs.enc.json;
    generate.acme = {
      domains = ["example.com" "*.example.com"];
      email = "ops@example.com";
      legoFlags = ["--dns" "cloudflare"];
      envRename.CLOUDFLARE_DNS_API_TOKEN = "CLOUDFLARE_PROJECT_TOKEN";
    };
  };
}
```

`legoFlags` selects the challenge provider and other
[Lego](https://go-acme.github.io/lego/) options. `envRename` maps the
provider's variable names to variables in the calling environment.
Supply `CLOUDFLARE_PROJECT_TOKEN` to the updater in this example.
To grant updates for a single challenge name, delegate its CNAME to
[acme-dns](../../acme-dns/README.md#register-a-name-and-issue-a-certificate).
For HTTP-01, set
`legoFlags = ["--http" "--http.webroot" "/srv/acme-${meta.id}"];`.
Give the updater write access to the webroot and let the HTTP server
traverse it.

A [lab VM](../../../docs/lab-vms.md#lab-values) gets a certificate for the
same names from the lab root, with no provider.

### Issue and update

Run `idr-update-certs` in the development shell to issue missing and due
certificates. To select one or more, give their names. If two files use
the same name, include the project-relative SOPS path.

```sh
idr-update-certs
idr-update-certs "tls-<role-id>"
idr-update-certs 'nix/role/web/certs.enc.json#tls-<role-id>'
```

For ACME, the updater renews after `generate.acme.renewAfter` days, or
when the declared domains or ACME directory change. Renew early enough
to deploy the new certificate to every consumer before the old one expires.
By default the key is due after the same interval as the certificate.
Set `rotate.interval` on the secret for an independent private key
schedule or `rotate = null` to keep the private key across renewals.
A certificate still expires even when its key stays the same. ACME
uses the current certificate and has no `nextOf`.

IDR saves the chain, private key and combined PEM in the declared SOPS
JSON or YAML file. Domains, issuer and issue date are public metadata.
Use JSON when a consumer reads that metadata during evaluation. Several
certificates can share a file with the same recipients. Review and commit
the staged changes, then deploy the machines that use the certificates.

To use another ACME authority such as [step-ca](../../step-ca/README.md),
set its directory URL and, if needed, a PEM file containing its trust root.
Configure the provisioner to issue certificates that cover the renewal
and deployment intervals.

```nix
# nix/role/database/flake-module.nix
top: {lib, ...}: let
  meta = top.self.idr.meta.roles.database;
in {
  # ... generated metadata and module

  idr.secrets."db-${meta.id}" = {
    sopsFile = ./certs.enc.json;
    generate.acme = {
      domains = ["db.internal.example.com"];
      email = "ops@example.com";
      acmeServer = "https://ca.example.com/acme/acme/directory";
      acmeRoot = ./ca-root.crt;
      legoFlags = ["--dns" "cloudflare"];
      renewAfter = 14;
    };
  };
}
```

Lego stores its account and certificate state under `$PRJ_DATA_DIR/lego`
(normally `.data/lego`). Preserve that directory between runs to reuse
accounts. `LEGO_PATH` can select a different directory.

### Certificate authorities

Use `generate.ca` for a root or an intermediate and `generate.certificate`
for a server or client. Set `issuer` to the signing CA's secret in the
same project. Omit it for a self-signed root.

This role issues certificates for mutual TLS between a server and a client.
Each gets a separate SOPS file. Use JSON for the authorities so any machine
can read their public certificates without receiving their signing keys.
Give the issuing job SOPS access to the CA files and all files under the
same root, even for a targeted update.

```nix
# nix/role/pki/flake-module.nix
top: {
  config,
  lib,
  ...
}: let
  meta = top.self.idr.meta.roles.pki;
  s = config.idr.secrets;
  root = s."root-${meta.id}";
  signer = s."signer-${meta.id}";
in {
  # ... generated metadata and module

  idr.secrets = {
    "root-${meta.id}" = {
      sopsFile = ./root.enc.json;
      generate.ca = {
        commonName = "Example Root";
        domains = ["internal.example" "192.0.2.1"];
        crossCertificates = 2;
        retainFor = "10day";
      };
    };
    "signer-${meta.id}" = {
      sopsFile = ./signer.enc.json;
      generate.ca = {
        issuer = root;
        commonName = "Example Services";
      };
    };
    "server-${meta.id}" = {
      sopsFile = ./server.enc.json;
      generate.certificate = {
        issuer = signer;
        usages = ["server"];
        subjectAltNames.dns = ["orders.internal.example"];
        subjectAltNames.ips = ["192.0.2.1"];
      };
    };
    "client-${meta.id}" = {
      sopsFile = ./client.enc.json;
      generate.certificate = {
        issuer = signer;
        usages = ["client"];
        commonName = "reader";
        organizations = ["Orders"];
        subjectAltNames.uris = ["spiffe://internal.example/reader"];
        subjectAltNames.emails = ["reader@internal.example"];
        validDays = 7;
        renewAfter = 3;
      };
    };
    "root-cert-${meta.id}".certificateOf = root;
    "next-root-cert-${meta.id}".nextOf = s."root-cert-${meta.id}";
    "roots-${meta.id}".trustBundleOf = root;
    "server-cert-${meta.id}".certificateOf = s."server-${meta.id}";
    "server-chain-${meta.id}".chainOf = s."server-${meta.id}";
    "client-chain-${meta.id}".chainOf = s."client-${meta.id}";
  };
}
```

Configure each peer to present its own chain with its private key and
verify the other peer with `roots-<role-id>`. Use `certificateOf` for a single
certificate, `chainOf` for the certificate followed by its issuers and
`trustBundleOf` for the authorities a verifier trusts. For a certificate
used in both directions set `usages = ["server" "client"];`.

A peer that trusts the intermediate directly can use a shorter path.
Give it `trustBundleOf = signer;` and let the server present
`issuerChainOf = s."server-${meta.id}";`. This chain carries that intermediate's
cross-certificates. The verifier must support an intermediate trust
anchor.

Use `subjectAltNames` for the DNS names and IP addresses clients connect
to. A CA's `domains` limits the names and addresses it can sign for. An
empty list allows all. A CA with `validDays = null` requests the longest
validity its issuer allows.

The development shell prepares missing private certificates unless `CI`
is set. Run `idr-update-certs --initialize` to prepare them explicitly.
`idr-update-certs` also reissues certificates when their declarations or
issuing authorities change. Updating an authority updates its descendants
in the same run. Set `rotate = null` to keep a key across reissuance or
`rotate.interval` for a separate key schedule.

### Rotate a private authority

Deploy the bundle containing the current and prepared CA before the
first promotion. On routine rotation, `idr-update-certs` promotes the
prepared CA and prepares its successor. Commit the updated files together.
Deploy all issuers and verifiers in any order within 24 hours. Allow
enough time for the last machine to switch before certificates expire.

- **New verifier, old peer.** The bundle includes earlier public authorities,
  even on a newly provisioned machine. `retainFor` sets a minimum. IDR
  keeps trust through the expiry of certificates it issued. Use `null`
  to keep all previous public authorities.
- **Old verifier, new peer.** The bundle already includes the next CA
  when the owner declares [`nextOf`](../../secrets/README.md#prepare-the-next-value).
  Cross-signing also lets a peer present a chain back to an earlier CA.
  `crossCertificates` counts the preceding authorities to reach. Use `0`
  to disable it or `null` for all available links. Each retiring CA signs
  its successor while its key is still available.

If another program issues certificates with the CA key, allow for the
last issuance under the old CA. For a seven-day credential issued 24
hours into the rollout, allow at least eight days plus time before
deployment, reload delays and clock margin. For
[host etcd](../../etcd/README.md#certificates-from-the-clusters-own-authority),
the members manage their own cross-certificates.

For emergency replacement, run `idr-update-certs --force "root-<role-id>"`
and deploy every affected machine. This drops earlier trust and
cross-signatures, replaces the current and prepared authorities and
reissues descendants.
Peers still on the old configuration can lose access, including quorum.
Ordinary rotation keeps earlier trust through the overlap, including any
broader permissions of previously issued certificates. Earlier signing
keys can still be recovered from Git by their original recipients. Replacing only a
leaf key leaves its old certificate valid under the same trusted root.
`rotate = null` keeps a key even on a forced run.

### Run in CI

Schedule the following command, for example daily. Supply the SOPS
decryption identities and the credentials each ACME challenge requires.

```sh
nix develop -c idr-update-certs
```

Shell startup generates the SOPS recipient policy. Have CI commit the
staged certificate changes or open a pull request when files changed.
Deploy the updated configuration to load the certificates into services.

### Use a certificate

For a flake declaration, `top.config.idr.secrets.<name>` is the private
key reference. Its `certificate` attribute groups related outputs for
options that accept a certificate, such as
[Envoy ingress](../../envoy/README.md#gateways).

| Field under `certificate` | Content |
| --- | --- |
| `cert` | Presentation chain for an issued server or client certificate |
| `certKey` | Private key for the chain |
| `certPem` | Combined private key and chain |
| `domains` | Declared domains |
| `caKey` | Private signing key of a CA |
| `caCert` | Current public CA certificate |
| `caChain` | Public path to the CA certificate followed by its presentation chain |
| `caBundle` | Public path to the trust bundle, including retained and prepared authorities |
| `isRoot` | Whether the authority is a self-signed root |

To issue certificates on a machine, give its signing service the CA's
`caKey`. Use `caBundle` for a verifier that takes a PEM path and `caCert`
when the verifier explicitly pins the current authority. From another project, `idr-lib.certificateAuthority "<name>" <SOPS file>`
reads that same public certificate.

A machine or modular service can select individual outputs in its own
`idr.secrets`. Use `combinedPemOf` when a program needs both parts in
one file. Here Envoy uses separate files for the listener's `portal`
secret. The role declares Envoy's mesh ID in its
[metadata](../../../docs/mk-role.md#role-metadata).

```nix
# nix/role/web/flake-module.nix
idr.meta.roles.web.ingressId = "aaaaaaaaaaaa";
```

```nix
# nix/role/web/nixos-module.nix
top: {
  config,
  lib,
  ...
}: let
  meta = top.self.idr.meta.roles.web;
  cfg = config.idr.roles.${meta.name};
in {
  # ... role options
  config = lib.mkIf cfg.enable {
    system.services."ingress-${meta.id}" = {config, ...}: let
      s = config.idr.secrets;
    in {
      imports = [top.inputs.idr.modules.service.envoy];
      idr.mesh.id = meta.ingressId;
      idr.secrets = {
        portalKey = top.config.idr.secrets."tls-${meta.id}";
        portalChain.chainOf = s.portalKey;
      };
      idr.envoy.resources.secrets = [
        {
          name = "portal";
          tls_certificate = {
            certificate_chain = s.portalChain;
            private_key = s.portalKey;
          };
        }
      ];
    };
  };
}
```

To read a certificate in your own module, use
[`idr.secrets-used`](../../secrets/README.md#take-a-secret-in-your-own-module)
and [connect the service](../../secrets/README.md#connect-a-service).
List machines of other projects that read the SOPS file in the owner's
`recipientMachines`. From another project, use
`idr-lib.certificate {name = "<name>"; sopsFile = <SOPS file>;}`
to read the issued outputs.

### Migrate existing certificates

Move each `idr.certs.<name>` declaration to `idr.secrets.<name>`, keeping
the name, `sopsFile` and `recipientMachines`. Move issuance settings into
`generate.acme` or, for an entry with `ca = true`, into `generate.ca`
and drop the `ca` flag. Change consumers of the old declaration to
`top.config.idr.secrets.<name>.certificate` in the same change. Keep
the existing SOPS file and Lego state. The updater can reuse issued
material and renew it on schedule.
