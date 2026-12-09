## Certificates

Manage certificates in the role that uses them. Before issuing, configure the
role's [secret recipients](../../docs/mk-role.md#optional-secrets).

Declare the certificate in the role's `flake-module.nix`. Include the role ID in
certificate names to avoid collisions between projects. For example:

```nix
idr.certs."tls-${(lib.importJSON ./meta.json).id}" = {
  sopsFile = ./certs.enc.json;
  domains = ["example.com" "*.example.com"];
  email = "ops@example.com";
  legoFlags = ["--dns" "cloudflare"];
  envRename.CLOUDFLARE_DNS_API_TOKEN = "CLOUDFLARE_PROJECT_TOKEN";
};
```

`legoFlags` selects the challenge provider and other [Lego](https://go-acme.github.io/lego/)
options. `envRename` is optional; it maps the provider's variable names to variables in the calling
environment, allowing different certificates to use different provider accounts.
In this example, supply `CLOUDFLARE_PROJECT_TOKEN` when running the updater.
List machines of other projects that use the certificate in its
`recipientMachines`.

For HTTP-01, set `legoFlags = ["--http" "--http.webroot" "/srv/acme"];`.
Give the updater write access to the webroot and let the HTTP server
traverse it. The server can read new challenge tokens under its own user.

### Issue and update

From the development shell, run:

```sh
idr-update-certs
```

The command issues missing certificates. It replaces a certificate when it has
been in use for at least `renewAfter` days or when its `domains` or ACME directory change.
`renewAfter` defaults to 30 days for an ACME certificate and 90 days for a
certificate authority. For an ACME certificate, set it well below the validity
that the authority issues. Pass certificate names to update only those
certificates.

```sh
idr-update-certs "tls-<id>"
```

For ACME certificates, the updater saves the certificate, private key, and
combined PEM file in the configured SOPS JSON or YAML file. The domains and
issue date are unencrypted.
Certificates can share a file; unrelated entries are preserved. Changed files
are staged in Git for review.

Another ACME authority, such as a private step-ca, issues a certificate
whose `acmeServer` names its directory; `acmeRoot` is the root of its TLS
where the system does not trust it. The directory URL is saved
unencrypted. Configure the [provisioner](../step-ca/README.md#an-authority)
to issue certificates for longer than the renewal and deployment interval.

```nix
idr.certs."db-${(lib.importJSON ./meta.json).id}" = {
  sopsFile = ./certs.enc.json;
  domains = ["db.internal.example.com"];
  email = "ops@example.com";
  acmeServer = "https://ca.example.com/acme/acme/directory";
  acmeRoot = ./ca-root.crt;
  legoFlags = ["--dns" "cloudflare"];
  envRename.CLOUDFLARE_DNS_API_TOKEN = "CLOUDFLARE_PROJECT_TOKEN";
};
```

Lego stores its account and certificate state under `$PRJ_DATA_DIR/lego`
(normally `.data/lego`). Preserve that directory between runs to reuse accounts.
`LEGO_PATH` can select a different directory.

### Certificate authorities

Set `ca = true` in the role's `flake-module.nix` to declare a certificate
authority. `idr-update-certs` creates the authority without an ACME account or
challenge. Omit `email` and `legoFlags`. The authority's certificate never
expires.

```nix
idr.certs."internal-${(lib.importJSON ./meta.json).id}" = {
  ca = true;
  sopsFile = ./authority.enc.json;
  domains = ["internal.example" "192.0.2.1"];
};
```

Use `domains` to limit the DNS names and IP addresses the authority may sign
for. Omit it or set it to `[]` to allow any name or IP address.

Programs that hold the authority's key issue their own certificates.

| Value in the same project | Content |
|---|---|
| `top.config.idr.certs.<name>.caKey` | Secret with the signing key |
| `top.config.idr.certs.<name>.caCert` | Public PEM file in the Nix store |

Configure connecting programs to trust the public certificate at `caCert`. From
another project, use `idr-lib.certificateAuthority "<name>" <SOPS file>`.
Both forms require a JSON `sopsFile`. A machine can read the public certificate
without becoming a recipient of the key.

When replacement is due, run `idr-update-certs` once and deploy once. The
documentation for the module that uses the authority describes how its programs
handle replacement.

### Run in CI

Schedule the following command, for example daily. Supply the SOPS decryption
identities and any credentials your ACME challenge provider requires.

```sh
nix develop -c idr-update-certs
```

Shell startup generates the SOPS recipient policy. Have CI commit the staged
certificate changes or open a pull request when files changed. Deploy the updated
configuration to load the certificates into services.

### Use a certificate

A role's `nixos-module.nix` receives the flake's `top`, and with it the
declaration. For an ACME certificate, `top.config.idr.certs.<name>` has three
[secrets](../secrets/README.md) and the domains:

| Field | Content |
|---|---|
| `cert` | Certificate chain |
| `certKey` | Private key |
| `certPem` | Combined private key and certificate chain |
| `domains` | The certificate's domains |

Give them to the options that take secrets. For example, configure an existing
LDAP instance with:

```nix
idr.ldap.main.cert = top.config.idr.certs."tls-${(lib.importJSON ./meta.json).id}".cert;
idr.ldap.main.certKey = top.config.idr.certs."tls-${(lib.importJSON ./meta.json).id}".certKey;
```

The machine that uses a certificate becomes a recipient of its SOPS file.
Services receive paths, access groups, and reload/restart targets through these
secrets. Issuance runs on the operator machine or in CI; servers and local VMs
use the deployed certificates.

To read a certificate's file in a service of your own, list the secret in
[`idr.secrets-used`](../secrets/README.md#take-a-secret-in-your-own-module),
so that the machine provides it:

```nix
# nix/role/web/nixos-module.nix
top: {config, lib, ...}: let
  roleName = "web-${(lib.importJSON ./meta.json).id}";
  cfg = config.idr.roles.${roleName};
  cert = top.config.idr.certs."tls-${(lib.importJSON ./meta.json).id}".certPem;
in {
  # ...
  config = lib.mkIf cfg.enable {
    idr.secrets-used = [cert];
    systemd.services.web.serviceConfig.LoadCredential = "cert:${cert.path}";
  };
}
```

From another project, `idr-lib.certificate {name = "<name>"; sopsFile = <SOPS file>;}`
gives the same fields.
