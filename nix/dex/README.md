## Dex

[Dex](https://dexidp.io) signs people in with the accounts that they have
elsewhere, such as at Google or Microsoft. Your applications know a single
[OpenID Connect](https://openid.net/developers/how-connect-works/) issuer,
Dex, whichever provider a person uses. If people have to change a password
themselves, or an application does not support OpenID Connect, use
[Authelia](../authelia/README.md).

### Google and Microsoft accounts

In this example, anybody with a Google or Microsoft account can sign in.
Enable the `auth` role on two machines. Both replicas serve sign-ins
and share a database in a [PostgreSQL cluster](../postgresql/README.md). An
[Envoy ingress](../envoy/README.md#gateways) publishes them, and an
[egress](../envoy/README.md#gateways) leads to the providers. The `auth`
role declares the mesh ID of its service in its
[metadata](../../docs/mk-role.md#role-metadata).

Create an OAuth client at [Google](https://dexidp.io/docs/connectors/google/)
and an application at [Microsoft](https://dexidp.io/docs/connectors/microsoft/)
with the redirect URI `https://auth.example.com/callback`. Let both accept
any account: at Google choose the audience `External` and publish the
application, at Microsoft choose the accounts of any organization and
personal accounts. Put the client secrets that you receive in
`providers.enc.json`.

```nix
# nix/role/auth/flake-module.nix
idr.meta.roles.auth.authId = "aaaaaaaaaaaa";
```

```nix
# nix/role/database/nixos-module.nix, in the db service
idr.postgresql.clients.auth = {
  meshId = top.self.idr.meta.roles.auth.authId;
  psk = {sopsFile = ./auth-db.enc.json; key = "psk"; generate.wireguard.psk = true;};
};
```

```nix
# nix/role/auth/nixos-module.nix, in the role's config = lib.mkIf cfg.enable { ... }
system.services."auth-${meta.id}" = {config, ...}: let
  db = top.self.nixosConfigurations.db1.config.system.services."db-${top.self.idr.meta.roles.database.id}";
in {
  imports = [
    top.inputs.idr.modules.service.dex
    db.idr.postgresql.clients.auth.module
  ];
  idr.mesh = {
    id = meta.authId;
    rolling.enable = true;
  };
  idr.envoy.gateways.public = {
    id = top.self.idr.meta.roles.ingress.ingressId;
    psk = {sopsFile = ./edge.enc.json; key = "psk"; generate.wireguard.psk = true;};
    ingress.tlsListeners = ["https"];
  };
  idr.envoy.gateways.outbound = {
    id = top.self.idr.meta.roles.egress.egressId;
    psk = {sopsFile = ./egress.enc.json; key = "psk"; generate.wireguard.psk = true;};
    egress.hosts = [
      "accounts.google.com:443"
      "oauth2.googleapis.com:443"
      "www.googleapis.com:443"
      "login.microsoftonline.com:443"
      "graph.microsoft.com:443"
    ];
  };
  idr.dex = {
    ingress.gateways = ["public"];
    settings = {
      issuer = "https://auth.example.com";
      oauth2.skipApprovalScreen = true;
      storage = let
        pg = config.idr.postgresql-client.auth;
      in {
        type = "postgres";
        config = {
          inherit (pg) host port database user;
          ssl.mode = "disable";
        };
      };
      connectors = [
        {
          type = "google";
          id = "google";
          name = "Google";
          config = {
            clientID = "1234567890-example.apps.googleusercontent.com";
            clientSecret = {sopsFile = ./providers.enc.json; key = "google";};
            redirectURI = "https://auth.example.com/callback";
          };
        }
        {
          type = "microsoft";
          id = "microsoft";
          name = "Microsoft";
          config = {
            clientID = "00000000-0000-0000-0000-000000000000";
            clientSecret = {sopsFile = ./providers.enc.json; key = "microsoft";};
            redirectURI = "https://auth.example.com/callback";
          };
        }
      ];
    };
  };
};
```

```nix
# In the ingress service, with HTTPS and a certificate for auth.example.com
imports = [
  top.self.nixosConfigurations.auth1.config.system.services."auth-${top.self.idr.meta.roles.auth.id}".idr.envoy.gateways.public.module
];
```

```nix
# In the egress service, with a DNS upstream and a route to TCP port 443
imports = [
  top.self.nixosConfigurations.auth1.config.system.services."auth-${top.self.idr.meta.roles.auth.id}".idr.envoy.gateways.outbound.module
];
```

`settings` is [Dex's configuration](https://dexidp.io/docs/configuration/) as
Nix attributes. Any [connector](https://dexidp.io/docs/connectors/) works, and
a secret can take the place of any string. For a setting that names a file,
the secret's content is the file.

**Anybody can sign in to every application**, since Dex has no rules per
application. Decide in the application what a new person may do, or restrict
it to some connectors with `allowedConnectors` in the client's `settings`.

**Recognize people by `sub`, not by their email address.** An account at
Google and one at Microsoft are two people to an application, even with the
same address. The address from Microsoft is the name that the person signs in
with. Dex reports it as verified without a check.

To admit only the accounts of one company, set `hostedDomains` for Google and
`tenant` to the ID of the company's tenant for Microsoft. The value
`organizations` admits the work and school accounts of every company.

The mesh encrypts the connection to the database. Dex also supports
[others](https://dexidp.io/docs/configuration/storage/). For a PostgreSQL
server outside the mesh, add its host and port to `egress.hosts`, omit `ssl`
so that Dex verifies the server's certificate, and give `password` as a secret.

### Applications

Declare each application as a client in the `auth` role. The application
imports the client's module and receives the client ID and secret. Each has a
[SOPS file](../secrets/README.md#generate-a-sops-value) of its own, as the
application's machine can read the whole file. Here `shop` is an application
of your own, published by the same ingress as Dex.

```nix
# nix/role/shop/flake-module.nix
idr.meta.roles.shop.shopId = "bbbbbbbbbbbb";

# In the auth service
idr.dex.clients.shop = {
  secret = {sopsFile = ./shop.enc.json; key = "oidc"; generate.password.length = 64;};
  rotation.names = ["shop" "shop-b" "shop-c"];
  settings.redirectURIs = ["https://shop.example.com/callback"];
};

# In the shop role
system.services."shop-${meta.id}" = {config, ...}: let
  auth = top.self.nixosConfigurations.auth1.config.system.services."auth-${top.self.idr.meta.roles.auth.id}";
  oidc = config.idr.dex-client.shop;
in {
  imports = [auth.idr.dex.clients.shop.module];
  idr.mesh.id = meta.shopId;
  # The shop reaches the issuer by its public name.
  idr.mesh.peers.${top.self.idr.meta.roles.ingress.ingressId}.names = ["auth.example.com"];
  idr.secrets-restarts = [oidc.clientSecret.restartTarget];
  systemd.service = {
    serviceConfig.LoadCredential = "oidc:${oidc.clientSecret.path}";
    environment = {
      OIDC_ISSUER = oidc.issuer;
      OIDC_CLIENT_ID = oidc.clientID;
      OIDC_CLIENT_SECRET_FILE = "%d/oidc";
    };
  };
};

# In the ingress service
idr.mesh.peers.${top.self.idr.meta.roles.shop.shopId}.inbound.https = {
  proto = "tcp";
  port = 443;
};
```

`settings` of a client takes the other fields of Dex's `staticClients`. In
`trustedPeers` and `ssoSharedWith`, refer to another declared client by its
`ids`, which include those of its rotation:
`trustedPeers = config.idr.dex.clients.tickets.ids;`. Public clients go into
`idr.dex.settings.staticClients`, in Dex's own format.

### Directory accounts

A [directory](../ldap/README.md#a-directory) is a connector too. Declare
`auth` as its client and import the module.

```nix
# In the auth service, with any other connectors in the same list
imports = [
  top.self.nixosConfigurations.directory1.config.system.services."directory-${top.self.idr.meta.roles.directory.id}".idr.ldap.clients.auth.module
];
idr.dex.settings.connectors = let
  ldap = config.idr.ldap-client.auth;
in [{
  type = "ldap";
  id = "ldap";
  name = "Staff";
  config = {
    host = "${ldap.host}:${toString ldap.port}";
    insecureNoSSL = true;
    inherit (ldap) bindDN;
    bindPW = ldap.password;
    userSearch = {
      baseDN = "ou=users,${ldap.baseDN}";
      filter = "(!(pwdReset=TRUE))";
      username = "uid";
      idAttr = "uid";
      emailAttr = "mail";
      nameAttr = "cn";
    };
    groupSearch = {
      baseDN = "ou=groups,${ldap.baseDN}";
      filter = "(objectClass=groupOfUniqueNames)";
      userMatchers = [{userAttr = "DN"; groupAttr = "uniqueMember";}];
      nameAttr = "cn";
    };
  };
}];
```

The filter leaves out people who still have to change a temporary password,
which they do in [Authelia](../authelia/README.md#ldap). The mesh encrypts the
connection.

### Sessions and second factors

Dex's sessions are experimental. IDR enables them when you set `sessions` or
`mfa`. With sessions, Dex renews the tokens of an application without asking
the provider, so `expiry.refreshTokens.absoluteLifetime` limits how long
somebody whom the provider has removed keeps access.

```nix
# In the auth service
idr.dex.settings = {
  sessions = {
    cookieEncryptionKey = {sopsFile = ./auth.enc.json; key = "cookies"; generate.password.length = 32; rotate = null;};
    absoluteLifetime = "12h";
    ssoSharedWithDefault = "all";
  };
  mfa = {
    authenticators = [{id = "totp"; type = "TOTP"; config.issuer = "Example";}];
    defaultMFAChain = ["totp"];
  };
  expiry.refreshTokens.absoluteLifetime = "168h";
};
```

### A single instance

Without `settings.storage`, Dex keeps an SQLite database in the service's
[data directory](../systemd/README.md#data-directories-of-modular-services).
Leave `rolling.enable` out.

```nix
# In the auth role
disko.devices.zpool.p1.datasets."auth-${meta.id}".type = "zfs_fs";

# In the auth service
idr.dataDirs.default = {path = "/p1/auth-${meta.id}"; requiredMount = true;};
```

### Rotate secrets

A client has a single secret in Dex, so `rotation` reserves three client IDs
that take turns. Run
[`idr-rotate-keys --generated`](../../docs/key-rotation.md#generated-secrets),
commit the change and deploy Dex and the application in either order within
48 hours. Wait as long before the next rotation. Dex restarts to read a
secret, one replica at a time.

People keep their identity in the application, since `sub` does not depend on
the client ID. A refresh token does, so where the application uses them,
people have to sign in again once it has switched. Omit `rotation` and set
`secret.rotate = null` for an application that keeps refresh tokens for long
or whose tokens go to services that expect a fixed `aud`. To replace such a
secret, add a second client, switch the application and remove the first.

To replace a connector's secret, create a new one at the provider, deploy it
and then delete the old one.

### Backups and upgrades

The database holds signing keys, refresh tokens and second factors.
[Back up](../postgresql/README.md#backups) the PostgreSQL cluster, or the
dataset of a [single instance](../backup/README.md).

A new version of Dex migrates the database when its first replica starts.
Back up before an upgrade and deploy all replicas together. An upgrade can
end the sessions.

### Monitoring

With [telemetry](../telemetry/README.md) the collector scrapes each replica.
Alerts report HTTP errors, slow answers, high CPU use, connectors that Dex
cannot open and failed rotations of the signing keys. Dex logs every sign-in,
failed ones included, with the person's name and address. Leave fields out
with `settings.logger.excludeFields`.
