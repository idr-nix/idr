## Forgejo

Run one Forgejo 17 instance, or let the [mesh](../mesh/README.md) elect
one of several candidates. Start with SQLite and the service directory.
This example uses [Authelia](../authelia/README.md) with the
[LDAP directory](../ldap/README.md) and an [Envoy gateway](../envoy/README.md)
that serves both public names.

```nix
# In the role
system.services.forge = {config, ...}: {
  imports = [top.inputs.idr.modules.service.forgejo];
  idr.mesh.id = id;
  idr.mesh.peers.${ingressId}.names = ["auth.example.com"];
  idr.secrets.ingress-psk = {sopsFile = ./ingress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  idr.envoy.gateways.public = {
    id = ingressId;
    psk = top.inputs.idr.lib.secretSourceOf config.idr.secrets.ingress-psk;
  };
  idr.forgejo = {
    ingress.gateways = ["public"];
    settings = {
      DEFAULT.APP_NAME = "Example Forge";
      server.ROOT_URL = "https://git.example.com/";
      service = {
        ENABLE_INTERNAL_SIGNIN = false;
        ENABLE_BASIC_AUTHENTICATION = false;
        ALLOW_ONLY_EXTERNAL_REGISTRATION = true;
        REQUIRE_EXTERNAL_REGISTRATION_PASSWORD = false;
      };
      oauth2_client = {
        ENABLE_AUTO_REGISTRATION = true;
        USERNAME = "preferred_username";
        ACCOUNT_LINKING = "disabled";
      };
      openid = {ENABLE_OPENID_SIGNIN = false; ENABLE_OPENID_SIGNUP = false;};
    };
    authSources.authelia = {
      type = "oauth";
      settings = {
        provider = "openidConnect";
        key = "forgejo";
        secret = {sopsFile = ./forge.enc.json; key = "oidc";};
        auto-discover-url = "https://auth.example.com/.well-known/openid-configuration";
        admin-group = "forgejo-admins";
        scopes = ["openid" "email" "profile" "groups"];
      };
    };
    organizations.acme = {
      settings.visibility = "private";
      owners.groups = ["forgejo-admins"];
      repositories.site.settings.private = true;
      teams.writers = {
        members.groups = ["developers"];
        repositories = ["site"];
        settings.units_map."repo.code" = "write";
      };
    };
  };
};
```

Import `forge.idr.envoy.gateways.public.module` on the gateway. Serve
the two domains with TLS, normalize paths, merge slashes and reject or
redirect escaped slashes. Allow the forge's mesh ID to reach port 443 there
for discovery and code exchange. Without a gateway or peer grant the
service is private. Health and metrics stay off the public routes.

Add a confidential client to the portal and store its password digest
there. Use the same subject, login and mail attributes across deployments.

```nix
system.services.auth.idr.authelia.settings.identity_providers.oidc.clients = [{
  client_id = "forgejo";
  client_secret = {sopsFile = ./portal.enc.json; key = "forgejo-digest";};
  redirect_uris = ["https://git.example.com/user/oauth2/authelia/callback"];
  scopes = ["openid" "email" "profile" "groups"];
  token_endpoint_auth_method = "client_secret_basic";
  authorization_policy = "one_factor";
  consent_mode = "implicit";
}];
```

### Accounts and access

Use Forgejo's app.ini sections in `settings`. A setting can take a secret
reference, for example `database.PASSWD = {sopsFile = ./db.enc.json; key =
"password";};`. Supply a different compatible build with `package`.
Registration, anonymous access, password sign-in and the authentication
sources are independent. Omit the sign-in restrictions above for mixed
login. For direct LDAP use `type = "ldap"` or `"ldap-simple"` with
the corresponding `forgejo admin auth add-ldap` or `add-ldap-simple`
flags under `settings`. Give `bind-password` as a secret.
To retire a source, disable it in Forgejo before removing its declaration.
Forgejo keeps omitted sources and their login mappings in its database.

```nix
system.services.forge.idr.forgejo = {
  users.build = {
    settings = {email = "build@example.com"; admin = false;};
    password = {sopsFile = ./forge.enc.json; key = "build"; generate.password.length = 64; rotate = null;};
    repositories.tools = {
      create.auto_init = true;
      settings.private = true;
    };
  };
  organizations.acme.teams.writers.members.users = ["build"];
};
```

Local passwords initialize new accounts. Keep `rotate = null` on the
[generated password](../secrets/README.md#generate-a-sops-value) and change
the account password thereafter in Forgejo.
To manage an existing local account, verify its identity in Forgejo and
replace `password` with its numeric ID, for example `existingId = 42;`.
Give a human account its immutable `subject` instead of a password to
create it before login. Otherwise Forgejo creates it at first login.
Set `oidcSource` to the source name if several providers offer OpenID
Connect. Group names refer to team.toml and the provider's groups claim.
If a team combines group and individual grants, Forgejo adds group members
at login and deployment handles removals for the source. This preserves
individual grants when a user signs in without the group.
Keep the provider's authorization policy in step with directory access.

Use the REST fields in `create` for initialization and `settings` for
ongoing management. Deploy to apply changes and correct manual membership
or repository grants. Removing a managed account disables login.
Returning it restores access when the module disabled it. An operator's
suspension persists unless the declaration explicitly changes it. Omitted
teams and organizations retain their data. Assign a successor before
retiring the last owner. Keep the private `idr-admin` account and its
token for administration. On first installation the service waits for
the mesh declaration and creates this administrator before accepting
signups. After a failed application check the service
journal and the metrics `idr_forgejo_apply_failing` and
`idr_forgejo_apply_last_success_seconds`. Failures retry while Git runs.

### Git over HTTPS and SSH

With Forgejo's built-in git-credential-oauth application enabled, use
[git-credential-oauth](https://github.com/hickford/git-credential-oauth)
on the workstation. The first authenticated fetch or push opens a browser.

```nix
# Home Manager
{pkgs, ...}: {
  home.packages = [pkgs.git-credential-oauth];
  programs.git = {
    enable = true;
    settings.credential."https://git.example.com" = {
      helper = ["cache" "oauth"];
      oauthClientId = "a4792ccc-144e-407e-86c9-5e7d8d9c3269";
      oauthAuthURL = "/login/oauth/authorize";
      oauthTokenURL = "/login/oauth/access_token";
      oauthScopes = "read:user write:repository";
    };
  };
}
```

For SSH publish the advertised TCP port on the ingress. Forgejo keeps
the built-in server's host keys in its data directory.

```nix
system.services.forge.idr.forgejo = {
  ssh.gateways = ["public"];
  settings.server = {
    START_SSH_SERVER = true;
    BUILTIN_SSH_SERVER_USER = "git";
    SSH_PORT = 22;
    SSH_LISTEN_PORT = 2222;
  };
  authSources.authelia.settings.attribute-ssh-public-key = "ssh_keys";
};
```

For key synchronization, publish `sshPublicKey` in the team input.
Expose the [LDAP attribute](https://www.authelia.com/configuration/first-factor/ldap/) as an array of strings in Authelia and include
it in the client's claims policy. Forgejo synchronizes the keys on login.

```nix
system.services.auth.idr.authelia.settings = {
  authentication_backend.ldap.attributes.extra.sshPublicKey = {
    name = "ssh_keys";
    value_type = "string";
    multi_valued = true;
  };
  identity_providers.oidc = {
    claims_policies.forge = {
      id_token = ["ssh_keys"];
      custom_claims.ssh_keys.attribute = "ssh_keys";
    };
    clients = [{client_id = "forgejo"; claims_policy = "forge";}];
  };
};
```

### Outbound connections

Use a forward proxy for remote Git and HTTP requests. The webhook grant
can have a separate policy. Add static destinations with `egress.hosts`
on an Envoy gateway and import each gateway's module there. Keep uplink
routes on the gateway.

```nix
system.services.forge = {config, ...}: {
  idr.secrets.outbound-psk = {sopsFile = ./outbound-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  idr.envoy.gateways.outbound = {
    id = outboundId;
    psk = top.inputs.idr.lib.secretSourceOf config.idr.secrets.outbound-psk;
    egress = {
      listeners = [];
      forwardProxy.hostnames = ["codeberg.org"];
    };
  };
  idr.forgejo.egress.gateway = "outbound";
  idr.forgejo.egress.webhookGateway = "outbound";
};
```

### Takeover and maintenance

Use one [PostgreSQL client](../postgresql/README.md) for the forge ID and
a separate [Ceph client](../ceph/README.md) for storage. Declare a shared
RBD image with exclusive locking. Give all candidates the same service
name, account numbers, IDs, image, application settings and secrets.

```nix
# In the role, alongside the settings above
users.groups.forge.gid = 15102;
users.users.forge = {isSystemUser = true; uid = 15102; group = "forge";};
system.services.forge = {config, ...}: {
  imports = [db.idr.postgresql.clients.forge.module];
  idr.postgresql-client.forge.replicas.enable = true;
  idr.forgejo = {
    postgresqlClient = "forge";
    ha = {user = "forge"; client = "git"; image = "rbd/forge";};
  };
  services.storage = {
    imports = [ceph.idr.ceph.clients.git.module];
    idr.mesh.id = storageId;
  };
};
```

Only the active candidate mounts the image and serves Git. Writes to the
image are synchronous so an acknowledged push survives a host crash.
Allow for storage latency on writes and a brief interruption at takeover.
The mesh allows 120 seconds for lock recovery, startup and readiness
checks. Add a replacement with the same configuration.
Follow the [singleton maintenance procedure](../mesh/README.md#a-single-active-instance)
to drain a candidate before retirement. Keep the image and database.
For a single instance, an imported PostgreSQL client also works without
HA. Otherwise use SQLite or set the native database section.

Back up the whole state directory (`/var/lib/private/forgejo-forge` for
the local example or `/srv/forgejo-forge/data` on RBD) together with the
database and any external object stores. Stop writes across the snapshot,
including takeover on other candidates. Restore them together before
starting a replacement. Preserve the generated signing and encryption
keys, ownership record, token and SSH host keys. Rotate external credentials
by deploying overlapping provider credentials where supported, changing
the secret and then retiring the old credential. For providers accepting
one secret, coordinate the cutover. Replacing an encryption key requires
migrating the data it protects first.
