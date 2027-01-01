## Authelia

Run [Authelia](https://www.authelia.com) as a login portal, single sign-on
for applications behind an [Envoy ingress](../envoy/README.md), and an
OpenID Connect provider.

Import `modules.service.authelia` into a modular service. Write Authelia's own
configuration, as described in the
[default package's configuration template (4.39.28)](https://github.com/authelia/authelia/blob/v4.39.28/config.template.yml),
under `idr.authelia.settings`. Authelia listens on port 9091 of its private
network namespace. On the [mesh](../mesh/README.md), no peer reaches it
unless its entry lists the port in `inbound`.

### Shared storage and sessions

Enable the same `auth` role on several machines. The replicas share a mesh
ID, a PostgreSQL or MySQL database, Redis sessions and the same users,
storage key, session secret and any OIDC keys and HMAC secret. Provide
the database and Redis separately. Each machine stores its filesystem
notifications in its own `p1/authelia-<role-id>` dataset. The roles declare
their services' mesh IDs in their [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/auth/flake-module.nix
idr.meta.roles.auth.authId = "aaaaaaaaaaaa";

# nix/role/redis/flake-module.nix
idr.meta.roles.redis.redisId = "dddddddddddd";

# nix/role/database/flake-module.nix
idr.meta.roles.database.dbId = "eeeeeeeeeeee";
```

```nix
# nix/role/auth/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.auth;
  cfg = config.idr.roles.${meta.name};
  database = top.self.idr.meta.roles.database;
  redis = top.self.idr.meta.roles.redis;
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the authentication portal role";

  config = lib.mkIf cfg.enable {
    system.services."auth-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.authelia];
      idr.mesh.id = meta.authId;
      idr.mesh.rolling.enable = true;
      idr.mesh.peers = {
        ${redis.redisId}.psk = {sopsFile = ./redis-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        ${database.dbId}.psk = {sopsFile = ./postgres-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      };
      idr.dataDirs.default = {
        path = "/p1/authelia-${meta.id}";
        requiredMount = true;
      };
      idr.authelia = {
        secrets = {
          "storage.encryption_key" = {sopsFile = ./authelia.enc.json; key = "storage_key"; generate.password.length = 64; rotate = null;};
          "storage.postgres.password" = {sopsFile = ./authelia.enc.json; key = "postgres";};
          "session.secret" = {sopsFile = ./authelia.enc.json; key = "session"; generate.password.length = 64; rotate = null;};
          "session.redis.password" = {sopsFile = ./authelia.enc.json; key = "redis";};
        };
        users.alice = {
          displayname = "Alice";
          email = "alice@example.com";
          groups = ["admins"];
          password = {sopsFile = ./authelia.enc.json; key = "alice";};
        };
        settings = {
          storage.postgres = {
            address = "tcp://${database.dbId}.mesh:5432";
            database = "authelia";
            username = "authelia";
          };
          session.redis = {host = "${redis.redisId}.mesh"; port = 6379;};
          session.cookies = [{
            domain = "example.com";
            authelia_url = "https://auth.example.com";
            default_redirection_url = "https://app.example.com";
          }];
          access_control = {
            default_policy = "deny";
            # The first rule that matches a request decides.
            rules = [
              {domain = ["app.example.com"]; resources = ["^/public(/.*)?$"]; policy = "bypass";}
              {domain = ["app.example.com"]; resources = ["^/admin"]; subject = ["group:admins"]; policy = "two_factor";}
              {domain = ["app.example.com"]; resources = ["^/admin"]; policy = "deny";}
              {domain = ["app.example.com"]; subject = ["group:admins" "group:staff"]; policy = "one_factor";}
            ];
          };
        };
      };
    };

    disko.devices.zpool.p1.datasets."authelia-${meta.id}".type = "zfs_fs";
  };
}
```

Each machine sets `idr.roles.${top.self.idr.meta.roles.auth.name}.enable = true`.
The browser-facing URL is `authelia_url`, which must be HTTPS below the
cookie's `domain`; mesh names are refused. The portal needs an
[ingress](#portal-through-an-ingress).

The database and Redis services import the corresponding mesh peer modules
from Authelia and list the ports in their own `inbound`
for Authelia's service ID. Reach a server outside the mesh through an
egress, as for [external LDAP](#ldap). Use an egress for external SMTP too.
Authelia checks its clock against `ntp.address` at start and only logs a
warning when it cannot reach it. Keep the host's clock synchronized for TOTP.

### A single instance

For SQLite and in-memory sessions, omit `idr.mesh.rolling`, `idr.mesh.peers`,
`settings.storage.postgres`, `settings.session.redis` and their passwords.
Keep the storage encryption key. Each SQLite instance is a separate portal.
For its [backups](#state-and-backups), add `pkgs` to the role's arguments and
`environment.systemPackages = [pkgs.sqlite];` beside the dataset.

To run outside the mesh, replace `idr.mesh.id` with a
[private namespace](../network/README.md#place-a-service). To keep an
existing ID, set `idr.mesh.enable = false` as well.

```nix
# In the auth role's config
idr.network.namespaces."login-${meta.id}" = {};

# In the auth service
idr.network.join = "login-${meta.id}";
```

Serve HTTPS through a trusted reverse proxy in the same namespace, forwarding
requests to `http://127.0.0.1:9091`. The automatic Envoy gateway declaration
requires the mesh.

On the host, the database is `/p1/authelia-<role-id>/data/db.sqlite3` and the
notification file is `/p1/authelia-<role-id>/data/notification.txt`. IDR binds
that `data` directory to Authelia's state directory before starting the service.
[Service data directories](../systemd/README.md#data-directories-of-modular-services)

### Settings

idr sets `server.address` from `idr.authelia.port` (9091), and these
defaults, which the settings replace:

| Setting | Default |
|---|---|
| `storage.local.path` | `<state>/db.sqlite3`, unless `storage` names another database |
| `notifier.filesystem.filename` | `<state>/notification.txt`, unless `notifier` names one |
| `authentication_backend.file.path` | the users file, with `users` or `usersFile` |
| `authentication_backend.password_reset.disable`, `password_change.disable` | `true` with `users` or `usersFile` |

Modules can contribute to the same list. Clients merge by `client_id` and
cookies by `domain`. In other lists use `_id` to merge matching entries. IDR
removes that field from the generated configuration. List entries keep the
order of their first occurrence, so use `lib.mkBefore` and `lib.mkAfter` to
order contributions to access rules.
For example, an application role can supply `client_id = "grafana"` and its
redirect URIs while the auth role supplies the same client's secret reference.

A `null` setting is omitted before applying defaults. For example,
`storage.local = null` still selects the SQLite default if no other backend
is configured.

### Secrets

Use runtime secret references in Authelia's native settings. For settings
that Authelia reads from a file, listed under
[environment variables](https://www.authelia.com/configuration/methods/secrets/#environment-variables),
you can also give a [secret reference or source](../secrets/README.md#secrets-in-module-options)
in `idr.authelia.secrets`. Define each secret in one place.
`storage.encryption_key` is required.

```nix
# In the auth service, written as {config, ...}: { ... }, with its own secret storage-key
idr.authelia.settings.storage.encryption_key = config.idr.secrets.storage-key;
idr.authelia.secrets."notifier.smtp.password" = {
  sopsFile = ./authelia.enc.json;
  key = "smtp";
};
```

Any other secret, such as a key in a list, goes into the settings as a
reference to a secret of the service:

```nix
# In the auth service, written as {config, ...}: { ... }
idr.secrets.oidc-jwk = {sopsFile = ./authelia.enc.json; key = "oidc_jwk";};
idr.authelia.settings.identity_providers.oidc.jwks = [{
  key_id = "main";
  key = config.idr.secrets.oidc-jwk;
}];
```

Authelia reads the secrets on the machine and drops trailing newlines.
Use [generated passwords](../secrets/README.md#generate-a-sops-value)
for storage, sessions and the OIDC HMAC. Keep `rotate = null` to preserve
database access, sessions and unexpired tokens. Use Authelia for hashes
and signing keys.

| Secret | Command |
|---|---|
| A user's password hash | `authelia crypto hash generate argon2` |
| An OIDC signing key | `authelia crypto pair rsa generate --directory .` |
| An OIDC client secret and its digest | `authelia crypto hash generate pbkdf2 --variant sha512 --random --random.length 72 --random.charset rfc3986` |

Each of `users` takes the fields of a user in Authelia's
[users file](https://www.authelia.com/reference/guides/passwords/#yaml-format),
with its password hash as a secret, and the machine writes the file.
`usersFile` takes a whole file in that format instead. To change a user,
edit it and deploy. To send users to an external password reset service, set
`settings.authentication_backend.password_reset.custom_url`: Authelia
links to it in place of a reset of its own. For a deployment-managed
writable file, leave both unset and set
`settings.authentication_backend.file.path` to a provisioned file in the
service's persistent state directory, writable by the service.

### Portal through an ingress

Choose the ingress in the `auth` role, as for any
[application of an ingress](../envoy/README.md#gateways). Authelia then adds a
virtual host for the hosts of the cookies' `authelia_url` to the ingress's
route table, a cluster named `<mesh id>-authelia`, and the ingress's
`inbound` entry for its port.

```nix
# nix/role/auth/nixos-module.nix, in the auth service
idr.envoy.gateways.public = {
  id = top.self.idr.meta.roles.ingress.ingressId;
  psk = {sopsFile = ./ingress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  ingress.certificates = [top.config.idr.secrets."tls-${meta.id}".certificate];
};
```

The ingress role imports
`top.self.nixosConfigurations.auth-1.config.system.services."auth-${top.self.idr.meta.roles.auth.id}".idr.envoy.gateways.public.module`.
To serve the same portal through several gateways, declare an
`idr.envoy.gateways.<name>.ingress` block for each. Each gateway imports
`idr.envoy.gateways.<name>.module` from the `auth` service. Authelia adds its
portal to that entry's route table and opens its mesh port to that gateway.

Browsers reach the ingress over HTTPS. The ingress reaches Authelia over the
mesh, whose WireGuard tunnel encrypts and authenticates the connection; it
sets the client's address and removes forwarded headers that clients send.

The public port can differ from `idr.authelia.port`. For example, use
`authelia_url = "https://apps.example.com:8443/authelia";` under
`settings.session.cookies` and serve HTTPS on port 8443 at the ingress.
Preserve that authority through Envoy so Authelia's URLs include the public
port. The cookie domain is still `example.com`.

An instance can serve one alphanumeric subpath, such as `/authelia`.
To share the host with an app, set `idr.authelia.portalVirtualHost = "apps";`
and define the `apps` virtual host with domain `apps.example.com:8443` in the
selected ingress route table. IDR adds the portal route before the app's
catchall and exempts just that route from external authorization. Ingresses
still use the mesh listener's root `/api/authz/ext-authz/` endpoint for checks.

### Protect an application

The ingress asks Authelia about each request to a protected route with Envoy's
[HTTP external authorization](https://www.authelia.com/integration/proxies/envoy/).
In the ingress role, give the connection manager two filters before its
router: one that removes identity headers that clients send, and the
authorization filter, off unless a route turns it on.

```nix
# nix/role/ingress/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.ingress;
  cfg = config.idr.roles.${meta.name};
  auth = top.self.idr.meta.roles.auth;
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services."ingress-${meta.id}" = {config, lib, ...}: let
      typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
      identity = ["remote-user" "remote-groups" "remote-email" "remote-name"];
      manager = options: {
        name = "envoy.filters.network.http_connection_manager";
        typed_config =
          typed "filters.network.http_connection_manager.v3.HttpConnectionManager"
          // {
            use_remote_address = true;
            # As Envoy's edge proxy best practices recommend. Authelia decides
            # on the normalized path, and identity headers have no other
            # spelling.
            normalize_path = true;
            merge_slashes = true;
            path_with_escaped_slashes_action = "UNESCAPE_AND_REDIRECT";
            common_http_protocol_options.headers_with_underscores_action = "REJECT_REQUEST";
            rds.route_config_name = "https";
            http_filters = [
              {
                name = "envoy.filters.http.header_mutation";
                typed_config =
                  typed "filters.http.header_mutation.v3.HeaderMutation"
                  // {mutations.request_mutations = map (header: {remove = header;}) identity;};
              }
              {
                name = "envoy.filters.http.ext_authz";
                disabled = true;
                typed_config =
                  typed "filters.http.ext_authz.v3.ExtAuthz"
                  // {
                    transport_api_version = "V3";
                    failure_mode_allow = false;
                    status_on_error.code = "ServiceUnavailable";
                    allowed_headers.patterns = map (header: {exact = header;}) ["authorization" "proxy-authorization" "accept" "cookie"];
                    http_service = {
                      path_prefix = "/api/authz/ext-authz/";
                      server_uri = {
                        uri = "http://${auth.authId}.mesh:9091";
                        cluster = "${auth.authId}-authelia";
                        timeout = "3s";
                      };
                      retry_policy = {retry_on = "connect-failure,reset"; num_retries = 2;};
                      authorization_request.headers_to_add = [
                        {key = "X-Forwarded-Proto"; value = "https";}
                        {key = "X-Forwarded-For"; value = "%DOWNSTREAM_DIRECT_REMOTE_ADDRESS_WITHOUT_PORT%";}
                      ];
                      authorization_response = {
                        allowed_upstream_headers.patterns = map (header: {exact = header;}) identity;
                        allowed_client_headers.patterns = [{exact = "set-cookie";}];
                        allowed_client_headers_on_success.patterns = [{exact = "set-cookie";}];
                      };
                    };
                  };
              }
              {
                name = "envoy.filters.http.router";
                typed_config = typed "filters.http.router.v3.Router";
              }
            ];
          }
          // options;
      };
    in {
      imports = [
        top.inputs.idr.modules.service.envoy
        top.self.nixosConfigurations.auth-1.config.system.services."auth-${auth.id}".idr.envoy.gateways.public.module
        top.self.nixosConfigurations.app-1.config.system.services."app-${top.self.idr.meta.roles.app.id}".idr.envoy.gateways.public.module
      ];
      # ... mesh ID, published ports, certificates, and the HTTPS listeners,
      # whose filter chains use (manager {stat_prefix = "https";})
    };
  };
}
```

The application's module turns the filter on for its virtual host, and lets
only the ingress reach its port. Requests then need a session that the
access control rules accept; the application gets the user in `Remote-User`,
`Remote-Groups`, `Remote-Email` and `Remote-Name`.

```nix
# nix/app/flake-module.nix
top: {
  flake.modules.service.app = {config, ...}: let
    name = "${config.idr.mesh.id}-app";
  in {
    imports = [top.inputs.idr.modules.service.envoy-gateways];
    # ... the application's process, listening on port 8080
    idr.mesh.peers.${config.idr.envoy.gateways.public.id}.inbound.http = {proto = "tcp"; port = 8080;};
    idr.envoy.gateways.public.ingress.envoy.resources = {
      routes = [{
        name = config.idr.envoy.gateways.public.ingress.routes;
        virtual_hosts = [{
          inherit name;
          domains = ["app.example.com"];
          typed_per_filter_config."envoy.filters.http.ext_authz" = {
            "@type" = "type.googleapis.com/envoy.extensions.filters.http.ext_authz.v3.ExtAuthzPerRoute";
            check_settings = {};
          };
          routes = [{match.prefix = "/"; route.cluster = name;}];
        }];
      }];
      # ... the cluster `name`, at ${config.idr.mesh.id}.mesh:8080
    };
  };
}
```

Authelia 4.39.28 includes the query in Envoy authorization requests. The
`query` criteria can match it, and an end-anchored resource rule also sees
the query suffix. The example's `^/public(/.*)?$` bypass covers bare
`/public` and its subpaths. A request such as `/public?view=summary` gets the
normal session check. Restrict sensitive paths by prefix, as `^/admin` above.
Without a session, a browser is sent to the portal and other clients get
`401`. While Authelia does not answer, the protected routes answer `503`.
Several ingress instances share one
`idr.envoy.gateways.public.id`; another ingress needs a filter of its own.

agentgateway's `extAuthz` policy passes Authelia's cookies to the
application instead of the browser, so it cannot keep Authelia's sessions.
Protect agentgateway with its OIDC policy instead.

### LDAP

Declare Authelia as a [directory client](../ldap/README.md#a-directory)
and import its module from a directory machine. In the shared storage
example, omit `users` and use the following backend. The reader account
is outside `ou=users`, so it cannot sign in at the portal.

```nix
# nix/role/auth/nixos-module.nix, in the auth service, written as {config, ...}: { ... }
imports = [
  top.inputs.idr.modules.service.authelia
  top.self.nixosConfigurations.db1.config.system.services."directory-${top.self.idr.meta.roles.directory.id}".idr.ldap.clients.authelia.module
];
idr.authelia.settings.password_policy.standard = {enabled = true; min_length = 15;};
idr.authelia.settings.authentication_backend = let
  ldap = config.idr.ldap-client.authelia;
in {
  password_reset.disable = true;
  password_change.disable = false;
  ldap = {
    implementation = "custom";
    inherit (ldap) address;
    base_dn = ldap.baseDN;
    additional_users_dn = "ou=users";
    additional_groups_dn = "ou=groups";
    user = ldap.bindDN;
    password = ldap.password;
    users_filter = "(&({username_attribute}={input})(objectClass=inetOrgPerson))";
    groups_filter = "(&(uniqueMember={dn})(objectClass=groupOfUniqueNames))";
    group_search_mode = "filter";
    attributes = {
      username = "uid";
      display_name = "cn";
      mail = "mail";
      member_of = "memberOf";
      group_name = "cn";
    };
  };
};
```

Importing an IDR LDAP client for the LDAP backend selects the patched
Authelia. It checks for restricted binds even during a rolling deployment.
With a [password volume](../ldap/README.md#replicas), the portal prompts
for a new password before granting a session. Changes use the user's LDAP connection. Keep password reset and
passkey login disabled. Fixed passwords stay read-only. For a directory
without a password volume, set
`password_change.disable = true`. Authelia retries startup while the
directory is unreachable.

For an external LDAPS directory use an [egress](../envoy/README.md#gateways)
with the server and port in `egress.hosts`. Authelia trusts the system's
certificates. For a private CA, set `settings.certificates_directory` to a
directory holding only its PEM certificate.

A deployment-supplied LDAP directory can support password changes and resets
when Authelia's bind account can update passwords. For resets, configure the
user's mail attribute, `settings.notifier.smtp` with your submission address
and sender, and `settings.identity_validation.reset_password.jwt_secret` as
a runtime secret reference. Enable the desired flows under
`settings.authentication_backend`.

### OpenID Connect and agentgateway

With `identity_providers.oidc`, Authelia is an OpenID Connect provider at its
`authelia_url`. Here agentgateway's UI signs its users in at Authelia, which
admits only the group `admins` for that client. The client's
`authorization_policy` decides who may sign in. The `access_control` rules
do not apply.

Declare the credential in the gateway role below. Authelia takes the
matching digest from one gateway's configuration. Only the gateway
machines need to decrypt the client secret.

```nix
# nix/role/auth/nixos-module.nix, in the auth service, written as {config, ...}: { ... },
# with the signing key as under Secrets
idr.secrets.oidc-jwk = {sopsFile = ./authelia.enc.json; key = "oidc_jwk";};
idr.authelia = {
  secrets."identity_providers.oidc.hmac_secret" = {sopsFile = ./authelia.enc.json; key = "oidc_hmac"; generate.password.length = 64; rotate = null;};
  settings.identity_providers.oidc = {
    jwks = [{key_id = "main"; key = config.idr.secrets.oidc-jwk;}];
    authorization_policies.operators = {
      default_policy = "deny";
      rules = [{subject = "group:admins"; policy = "one_factor";}];
    };
    clients = [{
      client_id = "agentgateway";
      client_name = "agentgateway";
      client_secret =
        top.self.nixosConfigurations.gateway1.config.system.services."gateway-${top.self.idr.meta.roles.llm-gateway.id}".idr.authelia-client.agentgateway.digest;
      authorization_policy = "operators";
      redirect_uris = ["https://gateway.example.com/oauth/callback"];
      scopes = ["openid" "profile" "email" "groups"];
      require_pkce = true;
      pkce_challenge_method = "S256";
      consent_mode = "implicit";
      token_endpoint_auth_method = "client_secret_basic";
    }];
  };
};
```

agentgateway reaches the issuer by its public name through the ingress.
Its entry for the ingress maps the name and the gateway machine trusts
the ingress's certificate.

```nix
# nix/role/llm-gateway/nixos-module.nix, in the role's config = lib.mkIf cfg.enable { ... }
system.services."gateway-${meta.id}" = {config, ...}: {
  imports = [
    top.inputs.idr.modules.service.agentgateway-server
    top.inputs.idr.modules.service.authelia-client
    top.inputs.idr.modules.service.envoy-gateways
  ];
  # ... mesh ID, and idr.envoy.gateways.public.ingress serving the UI at gateway.example.com
  idr.mesh.peers.${config.idr.envoy.gateways.public.id}.names = ["auth.example.com"];
  idr.authelia-client.agentgateway.secret.sopsFile = ./oidc.enc.json;
  idr.secrets.oidc-cookie = {sopsFile = ./gateway.enc.json; key = "cookie"; generate.random.bytes = 32; rotate = null;};
  idr.agentgateway-server = {
    oidcCookieSecret = config.idr.secrets.oidc-cookie;
    gateways.ui.port = 8081;
    ui = {
      gateways = ["ui"];
      policies.oidc = {
        issuer = "https://auth.example.com";
        clientId = "agentgateway";
        clientSecret = config.idr.authelia-client.agentgateway.secret;
        redirectURI = "https://gateway.example.com/oauth/callback";
        scopes = ["profile" "email" "groups"];
      };
    };
  };
};
```

The module uses [`generate.script`](../secrets/README.md#run-a-generator-in-ci)
with `rotate = null`. The SOPS field `secret.key` defaults to the
declaration name. Run this once from the project root in a trusted
development shell or CI before deploying.

```sh
idr-rotate-keys --only 'nix/role/llm-gateway/oidc.enc.json#agentgateway'
```

Commit the resulting JSON file. The secret is encrypted. The digest is
public metadata in the repository and the Nix store. Use
`client_secret_basic` or `client_secret_post` with a digest. To keep both
values encrypted, use the [manual command](#secrets) and supply separate
SOPS references for the application's `clientSecret` and Authelia's
`client_secret`, each in its own role.

In the ingress role, add
`idr.mesh.peers.${top.self.idr.meta.roles.llm-gateway.gatewayId}.inbound.https = {proto = "tcp"; port = 443;};`
to the `ingress` service. agentgateway fetches the issuer's discovery
document and keys when it loads the policy, so Authelia and the ingress must
answer then.

To rotate the credential, declare and generate a second pair under a new
name. Add a new client ID with the same callback and the new digest to
every Authelia replica. Once all replicas accept both clients, switch
the gateway's `clientId` and `clientSecret` together. Verify sign-in on
every gateway before removing the old registration and credential.
If the gateway switches clients between the start of a sign-in and the
browser's return, the user will need to start that sign-in again.

### State and backups

Keep the matching `storage.encryption_key` recoverable for each database
backup. Authelia uses that key to read stored second factors.
For a [single instance](#a-single-instance) with SQLite, take a consistent
backup before an upgrade, as root while Authelia is running. The copy stays in
the root-only directory on the `p1/authelia-<role-id>` dataset and survives a
reboot.

```console
# sqlite3 -readonly /p1/authelia-<role-id>/data/db.sqlite3 ".backup /p1/authelia-<role-id>/authelia-auth.sqlite3"
```

To restore, stop the service, restore `db.sqlite3` and its matching
encryption key, then start the service. A restart ends in-memory sessions.
Sessions stored in Redis survive an Authelia restart.

### Deployments

Authelia cannot reload. A change of its settings, package or secrets restarts
it, which signs out users whose sessions are in memory; protected routes answer
`503` until the ingress reaches it again. Its start waits until Authelia
answers `/api/health`, and the unit fails when Authelia refuses
its configuration or a users file, or cannot reach its database or LDAP; it
keeps retrying every five seconds. The journal reports validation failures
and names a file in the service's private runtime directory that holds the
validator's output, which can show secrets.

A new Authelia version migrates the database when it starts. Rolling back the
machine's generation does not migrate it back; restore the backup taken
before the upgrade, or migrate down with the newer version's
`authelia storage migrate down`.

To replace `storage.encryption_key`, encrypt the database with the new key
first, as the instance's user, then deploy the new key. The command reads the
current key from its file, which `systemctl cat auth-<role-id>.service` names
in `LoadCredential`, and asks for the new one:

```console
# systemctl stop auth-<role-id>.service
# authelia=$(systemctl cat auth-<role-id>.service | grep --only-matching '/nix/store/[^ ]*/bin/authelia' | head -1)
# key=$(systemctl cat auth-<role-id>.service | sed --quiet 's/^LoadCredential=authelia-storage-encryption-key://p' | head -1)
# systemd-run --pty --wait --collect --unit=auth-rekey-<role-id> \
    --property=DynamicUser=yes --property=User=authelia-auth-<role-id> --property=StateDirectory=authelia-auth-<role-id> \
    --property=RequiresMountsFor=/var/lib/private/authelia-auth-<role-id> \
    --property=LoadCredential=current:$key \
    --setenv=AUTHELIA_STORAGE_ENCRYPTION_KEY_FILE=/run/credentials/auth-rekey-<role-id>.service/current \
    $authelia storage encryption change-key --sqlite.path /var/lib/authelia-auth-<role-id>/db.sqlite3
Enter New Storage Encryption Key:
```

Authelia refuses to start with a key that does not match its database.

### Monitoring

`systemctl status auth-<role-id>.service` and its journal show the instance's state.
Inside the workload, `http://[::1]:9091/api/health` answers while it serves.
To export Prometheus metrics, set
`idr.authelia.settings.telemetry.metrics.enabled = true` on the service. A
[telemetry collector](../telemetry/README.md) on the machine reads them at
`telemetry.metrics.address`, by default TCP port 9959, unless that is a Unix
socket or has a host name other than `localhost`.

Route the metrics to [Mimir](../mimir/README.md#rules-and-alerts). The
[default alerts](../telemetry/README.md#alerts) in `idr-authelia` name the
machine and service. Each condition must hold for 15 minutes. Leave `le`
and the `exported_*` names available when choosing telemetry labels.

| Alert | Requests | What counts as a failure or delay |
|---|---|---|
| `IdrAutheliaRequestsFailing` | All HTTP requests | HTTP 5xx |
| `IdrAutheliaAuthorizationFailing` | Authorization checks from proxies | HTTP 400 or 5xx |
| `IdrAutheliaOidcFailing` | Each OpenID Connect endpoint | HTTP 5xx |
| `IdrAutheliaAuthenticationSlow` | Successful authentication attempts | Over five seconds |
| `IdrAutheliaOidcSlow` | HTTP 2xx and 3xx at each OpenID Connect endpoint | Over five seconds |

The failure alerts need at least five failures in ten minutes and a failure
rate above 5%. They exclude 4xx responses, including access denials, except
for HTTP 400 on proxy checks. For a 400, check that the proxy forwards the
original HTTPS scheme and a host covered by a session cookie domain. The
proxy rule counts all applications behind one Authelia instance together.

The delay alerts need at least ten requests in 15 minutes and more than
20% of them above five seconds.
