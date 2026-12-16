## step-ca

[step-ca](https://smallstep.com/docs/step-ca/) is a private certificate
authority on the [service mesh](../mesh/README.md). It issues people
short-lived client certificates after a login at the
[identity provider](../authelia/README.md), with their groups in them, and
services their certificates by ACME, in place of Let's Encrypt.

### An authority

Make the root and an intermediate once, on a machine of your own, and keep the
root's key offline:

```console
$ step certificate create "Example Root" root.crt root.key --profile root-ca
$ step certificate create "Example Intermediate" intermediate.crt intermediate.key \
    --profile intermediate-ca --ca root.crt --ca-key root.key
```

The intermediate's key and its password go in the role's SOPS file; both
certificates go in the role's folder.

```nix
# nix/role/ca/nixos-module.nix
config = lib.mkIf cfg.enable {
  system.services.ca = {
    imports = [top.inputs.idr.modules.service.step-ca];
    idr.mesh.id = "5c5c5c5c5c5c";
    idr.dataDirs.default.path = "/persist/ca";
    idr.step-ca = {
      rootCertificate = ./root.crt;
      certificate = ./intermediate.crt;
      key = {sopsFile = ./ca.enc.json; key = "intermediate_key";};
      password = {sopsFile = ./ca.enc.json; key = "intermediate_password";};
      settings = {
        dnsNames = ["ca.example.com"];
        authority.provisioners = [{
          type = "ACME";
          name = "acme";
          claims = {defaultTLSCertDuration = "2160h"; maxTLSCertDuration = "2160h";};
        }];
      };
    };
  };
};
```

`settings` is step-ca's `ca.json`; a secret can stand for any value in it.
The module sets the certificates, the key and the address, port 9000 on the
mesh, and keeps the database in Badger in the state directory, which serves
one instance. Put `idr.dataDirs.default.path` on persistent storage so a
reboot keeps the authority's accounts and issuance records. For several
instances, configure a shared PostgreSQL or MySQL database in `settings.db`.
When `dataSource` uses an IDR PostgreSQL client's `url`, step-ca waits for a
successful query before starting. A deployment that changes
`settings` or the key applies it with a reload, and one that changes the
key's password or `db`, including its secrets, with a restart.

Peers reach the authority at `ca.example.com` with
`idr.mesh.peers.<id>.names`, and trust `root.crt`, as its clients check
step-ca's own certificate against it.

### People's certificates

An OIDC provisioner issues a certificate after a login at Authelia, for
12 hours here. Its template adds a URI name for each of the person's groups,
`urn:idr:group:<group>`, which Valkey's certificate login takes as the user
name:

```nix
# nix/role/ca/nixos-module.nix, in system.services.ca
idr.step-ca.settings.authority.provisioners = [{
  type = "OIDC";
  name = "people";
  clientID = "step";
  configurationEndpoint = "https://auth.example.com/.well-known/openid-configuration";
  listenAddress = "127.0.0.1:10000";
  claims = {defaultTLSCertDuration = "12h"; maxTLSCertDuration = "12h";};
  options.x509.template = ''
    {{- $sans := .SANs }}
    {{- range .Token.groups }}{{ $sans = append $sans (dict "type" "uri" "value" (printf "urn:idr:group:%s" .)) }}{{ end }}
    {"subject": {{ toJson .Subject }}, "sans": {{ toJson $sans }}, "keyUsage": ["digitalSignature"], "extKeyUsage": ["clientAuth"]}
  '';
}];
# The provider's keys, behind the ingress.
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

A person trusts the root once, then logs in in the browser for each
certificate:

```console
$ step ca bootstrap --ca-url https://ca.example.com --fingerprint <SHA-256 of root.crt>
$ step ca certificate alice@example.com alice.crt alice.key --provisioner people
```

The certificate expires on its own; removing someone from a group stops the
next one.

### Services' certificates

The ACME provisioner validates the names that a service asks for at the
service itself, as the mesh resolves them for step-ca: a peer's
`names`. Mesh workloads ask for their certificates with any ACME client, as
`step ca certificate`, Caddy or lego. A certificate that `idr-update-certs`
keeps in SOPS comes from step-ca with
[`acmeServer`](../idr/certs/README.md#issue-and-update). The example issues
90-day certificates for the updater's 30-day renewal interval. Use a
separate provisioner for clients that renew short-lived certificates.

### Through an ingress

People outside the mesh reach step-ca through an
[ingress](../envoy/README.md#gateways) that passes the TLS of `dnsNames`
through on its `https` listener:

```nix
# nix/role/ca/nixos-module.nix, in system.services.ca
idr.envoy.gateways.public = {
  id = "b2b2b2b2b2b2";
  psk = {sopsFile = ./ingress-psk.enc.json; key = "psk";};
};
idr.step-ca.gateways = ["public"];
```

The ingress imports the gateway's module, as for any application.
