## Authelia

Run [Authelia](https://www.authelia.com) as a workload on the
[IDR service mesh](../mesh/README.md): a login portal, single sign-on for
applications behind an [Envoy ingress](../envoy/README.md), and an OpenID
Connect provider.

Import `modules.service.authelia` into a modular service. Write Authelia's own
configuration, as described in the
[default package's configuration template (4.39.28)](https://github.com/authelia/authelia/blob/v4.39.28/config.template.yml),
under `idr.authelia.settings`. Authelia listens on port 9091 of its mesh
namespace. No peer reaches it unless its entry lists the port in `inbound`.

### A single instance

The `auth` role reads users and password hashes from a SOPS secret. Its
SQLite database and filesystem notifications live on the `p1/authelia`
dataset. With the pool's root dataset at `/p1`, ZFS mounts the child at
`/p1/authelia`.

```nix
# nix/role/auth/nixos-module.nix
top: {config, lib, ...}: let
  roleName = "auth-${(lib.importJSON ./meta.json).id}";
  cfg = config.idr.roles.${roleName};
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${roleName}.enable = lib.mkEnableOption "the authentication portal role";

  config = lib.mkIf cfg.enable {
    system.services.auth = {
      imports = [top.inputs.idr.modules.service.authelia];
      idr.mesh.id = "aaaaaaaaaaaa";
      idr.dataDirs.default = {
        path = "/p1/authelia";
        mount = true;
      };
      idr.authelia = {
        secrets."storage.encryption_key" = {sopsFile = ./authelia.enc.json; key = "storage_key";};
        users.alice = {
          displayname = "Alice";
          email = "alice@example.com";
          groups = ["admins"];
          password = {sopsFile = ./authelia.enc.json; key = "alice";};
        };
        settings = {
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

    disko.devices.zpool.p1.datasets.authelia.type = "zfs_fs";
  };
}
```

Each machine sets `idr.roles."auth-<id>".enable = true`. The browser-facing
URL is `authelia_url`, which must be HTTPS below the cookie's `domain`; mesh
names are refused. The portal needs an [ingress](#portal-through-an-ingress).

On the host, the database is `/p1/authelia/data/db.sqlite3` and the
notification file is `/p1/authelia/data/notification.txt`. IDR binds that
`data` directory to Authelia's state directory before starting the service.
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
idr.authelia.settings.storage.encryption_key = config.idr.secrets.storage-key;
idr.authelia.secrets."notifier.smtp.password" = {
  sopsFile = ./authelia.enc.json;
  key = "smtp";
};
```

Any other secret, such as a key in a list, goes into the settings as a
reference to a secret of the service:

```nix
system.services.auth = {config, ...}: {
  # ...
  idr.secrets.oidc-jwk = {sopsFile = ./authelia.enc.json; key = "oidc_jwk";};
  idr.authelia.settings.identity_providers.oidc.jwks = [{
    key_id = "main";
    key = config.idr.secrets.oidc-jwk;
  }];
};
```

Authelia reads the secrets on the machine; trailing newlines are dropped.
Make the values with Authelia's own commands:

| Secret | Command |
|---|---|
| Storage key, session and HMAC secrets | `authelia crypto rand --length 64 --charset alphanumeric` |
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
# nix/role/auth/nixos-module.nix
top: {config, lib, ...}: let
  roleName = "auth-${(lib.importJSON ./meta.json).id}";
  cfg = config.idr.roles.${roleName};
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services.auth = {
      # ... the instance as above
      idr.envoy.gateways.public = {
        id = "b2b2b2b2b2b2";
        psk = {sopsFile = ./ingress-psk.enc.json; key = "psk";};
        ingress.certificates = [top.config.idr.certs."tls-${(lib.importJSON ./meta.json).id}"];
      };
    };
  };
}
```

The ingress role imports
`top.self.nixosConfigurations.auth-1.config.system.services.auth.idr.envoy.gateways.public.module`.
To serve the same portal through several gateways, declare an
`idr.envoy.gateways.<name>.ingress` block for each. Each gateway imports
`auth.idr.envoy.gateways.<name>.module`. Authelia adds its portal to that
entry's route table and opens its mesh port to that gateway.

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
  roleName = "ingress-${(lib.importJSON ./meta.json).id}";
  cfg = config.idr.roles.${roleName};
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services.ingress = {config, lib, ...}: let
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
                        uri = "http://aaaaaaaaaaaa.mesh:9091";
                        cluster = "aaaaaaaaaaaa-authelia";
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
        top.self.nixosConfigurations.auth-1.config.system.services.auth.idr.envoy.gateways.public.module
        top.self.nixosConfigurations.app-1.config.system.services.app.idr.envoy.gateways.public.module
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
    idr.mesh.peers.${config.idr.envoy.gateways.public.id}.inbound = [{proto = "tcp"; port = 8080;}];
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

Authelia can take its users and groups from [IDR LDAP](../ldap/README.md)
on another machine. Authelia binds as a directory user that may read entries
of others, listed in the directory's `readers`. LDAP is read-only, so turn
off password resets and changes.

```nix
# nix/role/directory/nixos-module.nix
top: {config, lib, ...}: let
  roleName = "directory-${(lib.importJSON ./meta.json).id}";
  cfg = config.idr.roles.${roleName};
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    idr.ldap.main = {
      # ... domain components, certificate and root password
      allowedIPs = ["2001:db8::30"];  # the address of egress-1, Authelia's egress
      readers = ["authelia"];
      users.authelia = {
        firstName = "Authelia";
        lastName = "Service";
        mail = "authelia@example.com";
        hashedPassword = "$6$...";  # of the password that Authelia binds with
      };
    };
  };
}
```

Authelia reaches the directory through an [egress](../envoy/README.md#gateways),
which passes its LDAPS connections on as they are:

```nix
# nix/role/auth/nixos-module.nix, in the role's config = lib.mkIf cfg.enable { ... }
system.services.auth = {config, ...}: let
  ldaps = "${config.idr.mesh.id}-ldaps";
in {
  # ...
  idr.envoy.gateways.outbound = {
    id = "c3c3c3c3c3c3";
    psk = {sopsFile = ./egress-psk.enc.json; key = "psk";};
    egress = {
      domains = ["ldap.example.com"];
      listeners = ["ldaps"];
      envoy.resources = {
        listeners = [{
          name = "ldaps";
          filter_chains = [{
            name = ldaps;
            filters = [{
              name = "envoy.filters.network.tcp_proxy";
              typed_config = {
                "@type" = "type.googleapis.com/envoy.extensions.filters.network.tcp_proxy.v3.TcpProxy";
                stat_prefix = ldaps;
                cluster = ldaps;
              };
            }];
          }];
        }];
        clusters = [{
          name = ldaps;
          type = "LOGICAL_DNS";
          load_assignment = {
            cluster_name = ldaps;
            endpoints = [{lb_endpoints = [{endpoint.address.socket_address = {address = "ldap.example.com"; port_value = 636;};}];}];
          };
        }];
      };
    };
  };
  idr.authelia = {
    secrets."authentication_backend.ldap.password" = {sopsFile = ./authelia.enc.json; key = "ldap_bind";};
    settings.authentication_backend = {
      password_reset.disable = true;
      password_change.disable = true;
      ldap = {
        implementation = "custom";
        address = "ldaps://ldap.example.com:636";
        base_dn = "dc=example,dc=com";
        additional_users_dn = "ou=users";
        additional_groups_dn = "ou=groups";
        user = "uid=authelia,ou=users,dc=example,dc=com";
        users_filter = "(&({username_attribute}={input})(objectClass=inetOrgPerson)(!(uid=authelia)))";
        groups_filter = "(&(uniqueMember={dn})(objectClass=groupOfUniqueNames))";
        group_search_mode = "filter";
        attributes = {username = "uid"; display_name = "cn"; mail = "mail"; member_of = "memberOf"; group_name = "cn";};
      };
    };
  };
};
```

The egress role defines the listener and lets the egress connect to the
directory, which resolves `ldap.example.com` for it with the machine's
`idr.network.dns.nameservers`. The connections leave with the address of
the egress's host, which `allowedIPs` lists above.

```nix
# nix/role/egress/nixos-module.nix, in the role's config = lib.mkIf cfg.enable { ... }
system.services.egress = {
  imports = [
    top.inputs.idr.modules.service.envoy
    top.self.nixosConfigurations.auth-1.config.system.services.auth.idr.envoy.gateways.outbound.module
  ];
  idr.mesh.id = "c3c3c3c3c3c3";
  idr.network = {
    dns.upstream = "physical";
    links.physical.routes = top.idr-lib.uplinkRoutes [{proto = "tcp"; port = 636; destinations = ["2001:db8::10"];}];
  };
  idr.envoy.resources.listeners = [{
    name = "ldaps";
    address.socket_address = {address = "::"; port_value = 636;};
  }];
};
```

Authelia trusts the system's certificates; for a private CA, set
`settings.certificates_directory` to a directory holding only its PEM
certificate. Authelia does not start while LDAP is unreachable, and keeps
retrying.

A deployment-supplied LDAP directory can support password changes and resets
when Authelia's bind account can update passwords. For resets, configure the
user's mail attribute, `settings.notifier.smtp` with your submission address
and sender, and `settings.identity_validation.reset_password.jwt_secret` as
a runtime secret reference. Enable the desired flows under
`settings.authentication_backend`.

### OpenID Connect and agentgateway

With `identity_providers.oidc`, Authelia is an OpenID Connect provider at its
`authelia_url`. Here agentgateway's UI signs its users in at Authelia, which
admits only the group `admins` for that client.

```nix
# nix/role/auth/nixos-module.nix, in the role's config = lib.mkIf cfg.enable { ... }
system.services.auth = {config, ...}: {
  # ...
  idr.secrets = {
    oidc-jwk = {sopsFile = ./authelia.enc.json; key = "oidc_jwk";};
    agentgateway-client-digest = {sopsFile = ./authelia.enc.json; key = "agentgateway_digest";};
  };
  idr.authelia = {
    secrets."identity_providers.oidc.hmac_secret" = {sopsFile = ./authelia.enc.json; key = "oidc_hmac";};
    settings.identity_providers.oidc = {
      jwks = [{key_id = "main"; key = config.idr.secrets.oidc-jwk;}];
      authorization_policies.operators = {
        default_policy = "deny";
        rules = [{subject = "group:admins"; policy = "one_factor";}];
      };
      clients = [{
        client_id = "agentgateway";
        client_name = "agentgateway";
        client_secret = config.idr.secrets.agentgateway-client-digest;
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
};
```

Authelia keeps the client secret's digest; agentgateway gets the secret
itself, which the [command](#secrets) printed with it. A client's
`authorization_policy` decides who may sign in to it; `access_control` rules
do not apply.

agentgateway reaches the issuer by its public name through the ingress: its
entry for the ingress maps the name, the ingress lets it reach port 443, and
its workload trusts the ingress's certificate as the system does.

```nix
# nix/role/llm-gateway/nixos-module.nix, in the role's config = lib.mkIf cfg.enable { ... }
system.services.gateway = {config, ...}: {
  imports = [
    top.inputs.idr.modules.service.agentgateway-server
    top.inputs.idr.modules.service.envoy-gateways
  ];
  # ... mesh ID, and idr.envoy.gateways.public.ingress serving the UI at gateway.example.com
  idr.mesh.peers.${config.idr.envoy.gateways.public.id}.names = ["auth.example.com"];
  idr.secrets = {
    oidc-cookie = {sopsFile = ./gateway.enc.json; key = "cookie";};
    oidc-client = {sopsFile = ./gateway.enc.json; key = "agentgateway_client";};
  };
  idr.agentgateway-server = {
    oidcCookieSecret = config.idr.secrets.oidc-cookie;
    gateways.ui.port = 8081;
    ui = {
      gateways = ["ui"];
      policies.oidc = {
        issuer = "https://auth.example.com";
        clientId = "agentgateway";
        clientSecret = config.idr.secrets.oidc-client;
        redirectURI = "https://gateway.example.com/oauth/callback";
        scopes = ["profile" "email" "groups"];
      };
    };
  };
};
```

In the ingress role, add
`idr.mesh.peers."<gateway mesh id>".inbound = [{proto = "tcp"; port = 443;}];`
to `system.services.ingress`. agentgateway fetches the issuer's discovery
document and keys when it loads the policy, so Authelia and the ingress must
answer then.

### Shared storage and sessions

Several instances, on several machines, can share one service ID when they
share a PostgreSQL or MySQL database and Redis sessions, the same storage key,
session secret, OIDC keys and HMAC secret, and the same users: from LDAP, or the
same `users`. Each instance with its own SQLite database
or its sessions in memory is a separate portal whose sessions others do not
know. idr does not provision the database or Redis.

```nix
system.services.auth = {
  # ...
  idr.mesh.peers = {
    "dddddddddddd".psk = {sopsFile = ./redis-psk.enc.json; key = "psk";};
    "eeeeeeeeeeee".psk = {sopsFile = ./postgres-psk.enc.json; key = "psk";};
  };
  idr.authelia = {
    secrets = {
      "storage.postgres.password" = {sopsFile = ./authelia.enc.json; key = "postgres";};
      "session.secret" = {sopsFile = ./authelia.enc.json; key = "session";};
      "session.redis.password" = {sopsFile = ./authelia.enc.json; key = "redis";};
    };
    settings = {
      storage.postgres = {
        address = "tcp://eeeeeeeeeeee.mesh:5432";
        database = "authelia";
        username = "authelia";
      };
      session.redis = {host = "dddddddddddd.mesh"; port = 6379;};
    };
  };
};
```

The database and Redis services list Authelia's ports in their own `inbound`
for Authelia's service ID. Reach a server outside the mesh through an
egress instead, as for [LDAP](#ldap); so too for SMTP. Authelia checks its clock
against `ntp.address` at start, and only logs a warning when it cannot reach
it; keep the host's clock synchronized, as TOTP codes depend on it.

### State and backups

Keep the matching `storage.encryption_key` recoverable for each database
backup. Authelia uses that key to read stored second factors.
For the single-instance example, SQLite can take a consistent backup while
Authelia is running.

```console
# sqlite3 /p1/authelia/data/db.sqlite3 ".backup /root/authelia-auth.sqlite3"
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
current key from its file, which `systemctl cat auth.service` names in
`LoadCredential`, and asks for the new one:

```console
# systemctl stop auth.service
# authelia=$(systemctl cat auth.service | grep --only-matching '/nix/store/[^ ]*/bin/authelia' | head -1)
# key=$(systemctl cat auth.service | sed --quiet 's/^LoadCredential=authelia-storage-encryption-key://p' | head -1)
# systemd-run --pty --wait --collect --unit=auth-rekey \
    --property=DynamicUser=yes --property=User=authelia-auth --property=StateDirectory=authelia-auth \
    --property=LoadCredential=current:$key \
    --setenv=AUTHELIA_STORAGE_ENCRYPTION_KEY_FILE=/run/credentials/auth-rekey.service/current \
    $authelia storage encryption change-key --sqlite.path /var/lib/authelia-auth/db.sqlite3
Enter New Storage Encryption Key:
```

Authelia refuses to start with a key that does not match its database.

### Monitoring

`systemctl status auth.service` and its journal show the instance's state.
Inside the workload, `http://[::1]:9091/api/health` answers while it serves.
To export Prometheus metrics, set `telemetry.metrics.enabled = true`. A
[telemetry collector](../telemetry/README.md) on the machine reads them at
`telemetry.metrics.address`, by default TCP port 9959, unless that is a Unix
socket or has a host name other than `localhost`.
