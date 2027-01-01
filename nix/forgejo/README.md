## Forgejo

For [automatic takeover](#takeover-and-maintenance), enable this Forgejo 17
role on each candidate and add the shared storage settings below. A single
instance defaults to SQLite and the service directory.
This example uses [Authelia](../authelia/README.md) with the
[LDAP directory](../ldap/README.md) and an [Envoy gateway](../envoy/README.md)
that serves both public names. The role declares its service's mesh ID in
its [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/forge/flake-module.nix
idr.meta.roles.forge.forgeId = "f0f0f0f0f0f0";
```

```nix
# nix/role/forge/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
system.services."forge-${meta.id}" = let
  ingress = top.self.idr.meta.roles.ingress;
in {
  imports = [top.inputs.idr.modules.service.forgejo];
  idr.mesh.id = meta.forgeId;
  idr.mesh.peers.${ingress.ingressId}.names = ["auth.example.com"];
  idr.envoy.gateways.public = {
    id = ingress.ingressId;
    psk = {sopsFile = ./ingress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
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

Import the `forge` service's `idr.envoy.gateways.public.module` on the
gateway. Serve the two domains with TLS, normalize paths, merge slashes and
reject or redirect escaped slashes. Allow the forge's mesh ID to reach port
443 there for discovery and code exchange. Without a gateway or peer grant the
service is private. Health and metrics stay off the public routes.
To run Actions workflows, deploy [Forgejo Runner](../forgejo-runner/README.md).

Add a confidential client to the portal and store its password digest
there. Use the same subject, login and mail attributes across deployments.

```nix
# In the auth service
idr.authelia.settings.identity_providers.oidc.clients = [{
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

Removing `admin-group` or `admin-filter` stops new promotions. Demote
existing site administrators separately in Forgejo. Removing
`attribute-ssh-public-key` or `public-ssh-key-attribute` deletes the keys
that the source synchronized. Removing `synchronize-users` stops the
synchronization, and without `scopes` an OpenID Connect source requests
only `openid`.

To retire a source, disable it in Forgejo before removing its declaration.
Forgejo keeps omitted sources and their login mappings in its database.

```nix
# In the forge service
idr.forgejo = {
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
Connect. With an OIDC source selected, IDR disables email changes by all
external accounts, including LDAP users. Administrators can still edit
addresses. The first start of the service after sign-in matches the login
and primary email from team.toml, then records the account ID, source and
subject.

An explicit `settings.admin.EXTERNAL_USER_DISABLE_FEATURES` replaces the
default. Include `manage_email` to keep this protection or set the list to
`""` to opt out. A custom Forgejo package must support `manage_email` to
enforce it. It must also apply `skip-local-2fa` and delete synchronized keys
in `admin auth update-*`, or removing those settings leaves the access in
place.

Group names refer to team.toml and the provider's groups claim.
If a team combines group and individual grants, Forgejo adds group members
at login and deployment handles removals for the source. This preserves
individual grants when a user signs in without the group.
Keep the provider's authorization policy in step with directory access.

Use the REST fields in `create` for initialization and `settings` for
ongoing management. The declaration is applied when the service starts, as
it does after a deployment that changes it. A manual change to membership
or repository grants lasts until then: restart the service to correct one,
or to add a declared person who has signed in since.
Set a team's `settings.includes_all_repositories = true;`
to grant access to every repository in the organization. Remove that setting
to return to the team's `repositories` list.
A `units_map` grants at most `write`, and `admin` in it counts as `write`.
With a `permission` and no units in `settings`, the team keeps the units it
has, each at that level.
For a team that administers its repositories, set
`settings.permission = "admin";`. To take that back, replace it with the
units that the team keeps:

```nix
# In the forge service
idr.forgejo.organizations.acme.teams.maintainers.settings.units_map = {
  "repo.code" = "read";
  "repo.issues" = "read";
  "repo.pulls" = "read";
};
```

Without it the team stays an administrator. A lower `permission` alone
leaves the team every unit, at that level.

Removing a managed account disables login.
Returning it restores access when the module disabled it. An operator's
suspension persists unless the declaration explicitly changes it. Omitted
teams and organizations retain their data. Assign a successor before
retiring the last owner. Keep the private `idr-admin` account and its
token for administration. On first installation the service creates this
administrator before accepting signups. On the mesh it first waits for the
shared declaration.

Git can keep serving while IDR retries a change to a team or a branch
protection rule. Check the service journal on the machine named by
either [Mimir alert](../mimir/README.md#rules-and-alerts).

- `IdrForgejoProvisioningFailing` fires when `idr_forgejo_apply_failing`
  stays at `1` for ten minutes. It returns to `0` once IDR applies the
  declaration. A healthy instance can report the same
  `idr_forgejo_apply_last_success_seconds` for months.
- `IdrForgejoProvisioningStatusMissing` fires after five minutes without
  `idr_forgejo_apply_failing` while Forgejo runs. Outside the mesh,
  keep `settings.metrics.ENABLED` on so a successful scrape shows that
  Forgejo is running.

For [takeover](#takeover-and-maintenance), route `idr-mesh` and Forgejo
metrics to the same Mimir tenant so both alerts recognize the standby.

### Actions secrets and variables

Give a repository the credentials its trusted workflows need. This
example uses the [SonarQube scanner grant](../sonarqube/README.md#scan-from-any-ci-system)
of the `runner` service on `ci1`.
Store just the project analysis token in the
[SOPS file](../secrets/README.md#read-a-sops-secret), without a trailing newline.

```nix
# In the forge service
idr.forgejo.organizations.acme.repositories.site = {
  settings.has_actions = true;
  actions = {
    secrets.SONAR_TOKEN = {sopsFile = ./site.enc.json; key = "sonar";};
    variables.SONAR_HOST_URL =
      top.self.nixosConfigurations.ci1.config.system.services."runner-${top.self.idr.meta.roles.runner.id}".idr.sonarqube-scanner.checkout.url;
  };
};
```

In the scanner step's `env`, set `SONAR_TOKEN` to
`${{ secrets.SONAR_TOKEN }}` and `SONAR_HOST_URL` to
`${{ vars.SONAR_HOST_URL }}`. Variables are plain text. IDR reads
[Actions secrets](https://forgejo.org/docs/v17.0/user/actions/basic-concepts/#secrets)
from runtime files and Forgejo stores them encrypted.

Use the same `actions` settings under `users.build.repositories.tools`
for a personal repository or under `organizations.acme` for every
repository in the organization. Names are case-insensitive. A repository
value takes precedence over an organization value of the same kind and
name. Removing the override makes the inherited value available again.

Declaring an existing name puts it under IDR's control. To delete it,
remove the name and deploy with Actions enabled and its repository or
organization still declared. IDR leaves names it never managed alone.

To rotate the token, issue a second one, change the SOPS value and deploy
all Forgejo candidates. Verify a new scan and wait for jobs using the
old token to finish before revoking it.

### Store Actions artifacts and logs in S3

Give Forgejo a private bucket on a [Ceph RADOS gateway](../ceph/README.md#rados-gateways).
Runners upload artifacts and send logs to Forgejo as usual. Only Forgejo
needs the S3 credentials to serve downloads.

```nix
# In the ceph service of the storage role
idr.ceph.cluster.rgw = {
  endpoint = "http://${top.self.idr.meta.roles.gateway.s3Id}.mesh";
  users.forge.keys.FORGEJOACTIONS000001 = {sopsFile = ./forge-s3.enc.json; key = "secret"; generate.password.length = 40; rotate = null;};
  buckets.forgejo-actions.owner = "forge";
};

# In the s3 service of the gateway role
idr.ceph-rgw.clients.ci = {
  meshId = top.self.idr.meta.roles.forge.forgeId;
  psk = {sopsFile = ./forge-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  user = "forge";
  accessKey = "FORGEJOACTIONS000001";
  bucket = "forgejo-actions";
};
```

Include each Forgejo candidate among the recipients of the key and PSK.
Add this entry to the `imports` of the `forge` service.

```nix
({config, ...}: let
  gateway = top.self.nixosConfigurations.storage-1.config.system.services."s3-${top.self.idr.meta.roles.gateway.id}";
  s3 = config.idr.ceph-rgw-client.ci;
  storage = {
    STORAGE_TYPE = "minio";
    MINIO_ENDPOINT = s3.address;
    MINIO_USE_SSL = s3.tls;
    MINIO_BUCKET_LOOKUP = "path";
    MINIO_BUCKET = s3.bucket;
    MINIO_ACCESS_KEY_ID = s3.accessKey;
    MINIO_SECRET_ACCESS_KEY = s3.secretKey;
    SERVE_DIRECT = false;
  };
in {
  imports = [gateway.idr.ceph-rgw.clients.ci.module];
  idr.forgejo.settings = {
    "storage.actions_log" = storage;
    "actions.artifacts" = storage;
  };
})
```

[Forgejo](https://forgejo.org/docs/v17.0/admin/setup/storage/) calls its
S3 driver `minio`. This example assumes no separate `storage.minio`
section, which would take precedence for the connection settings.
`SERVE_DIRECT = false` keeps downloads on Forgejo's own URL.

Changing these settings does not move existing files. To switch from
the default local storage, keep the old settings for the first two steps.

1. Provision the bucket. Verify that the client copying the data can
   read the backed-up Actions directories and write to the bucket
   independently of Forgejo. With HA, draining the active candidate
   detaches its RBD image and withdraws its mesh access.
2. Pause dispatch, let jobs and uploads finish, then stop writes and
   takeover for a [consistent backup](#takeover-and-maintenance).
   From the backup of `server.APP_DATA_PATH`, copy `actions_log/` and
   `actions_artifacts/` to the same prefixes in the bucket, preserving
   relative paths and file contents.
3. Deploy the settings on all candidates. Open an old log and download
   an old artifact before resuming jobs. Verify a new run too before
   removing the local copies and retiring the migration client's access.

### Branch protection

Create `main` and run the pull request workflow once before requiring
its checks. Copy the full status name from the pull request. This rule
blocks direct pushes and requires one approval and a passing `test` job
from the `CI` workflow. The merge requirements also apply to repository
administrators.

```nix
# In the forge service
idr.forgejo.organizations.acme.repositories.site.branchProtections.main = {
  enable_push = false;
  enable_push_whitelist = false;
  push_whitelist_deploy_keys = false;
  unprotected_file_patterns = "";
  apply_to_admins = true;
  required_approvals = 1;
  enable_status_check = true;
  status_check_contexts = ["CI / test (pull_request)"];
};
```

Use `branchProtections` under `users.build.repositories.tools` for a
personal repository. Each key supplies Forgejo's `rule_name`, a
[branch name or pattern](https://forgejo.org/docs/v17.0/user/repository/protection/#protected-branches)
such as `"release/**"`. An exact name takes precedence. Otherwise
Forgejo applies the first matching pattern.

IDR updates only the declared REST fields of existing rules. Manage the
three push switches together. Forgejo clears both whitelist switches
when you disable pushes and clears deploy key access when you disable
the whitelist. IDR refuses to clear an enabled switch you omitted.
User and team lists ignore case and duplicates. Status names are
case-sensitive.

IDR leaves omitted rules in place. To remove the rule, replace the example's
assignment with `branchProtections.main = null;` on the repository.
Remove that line once all Forgejo candidates have deployed the change.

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
# In the forge service
idr.forgejo = {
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
# In the auth service
idr.authelia.settings = {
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
# In the forge service
idr.envoy.gateways.outbound = {
  id = top.self.idr.meta.roles.egress.egressId;
  psk = {sopsFile = ./outbound-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  egress = {
    listeners = [];
    forwardProxy.hostnames = ["codeberg.org"];
  };
};
idr.forgejo.egress.gateway = "outbound";
idr.forgejo.egress.webhookGateway = "outbound";
```

Forgejo's allow lists for migrations and webhooks follow the grants'
`forwardProxy.hostnames`. Your own `migrations.ALLOWED_DOMAINS` or
`webhook.ALLOWED_HOST_LIST` replaces them, and the proxy still refuses what
a grant lacks. Webhooks use only `egress.webhookGateway`. A migration from
GitHub needs `github.com` and `api.github.com`, and one over `http://`
needs `migrations.ALLOW_UNENCRYPTED = true` and `allowHttp` on the grant.

With `forwardProxy.allowPublic`, migrations by name also need
`idr.network.dns.upstream = "physical";` in the service, because Forgejo
refuses a name that it cannot resolve to a public address. That gives DNS
only, no route.

### Takeover and maintenance

Use one [PostgreSQL client](../postgresql/README.md) for the forge ID and
a separate [Ceph client](../ceph/README.md) for storage. Declare a shared
RBD image with exclusive locking. Give all candidates the same service
name, account numbers, IDs, image, application settings and secrets.

```nix
# nix/role/forge/flake-module.nix
idr.meta.roles.forge.storageId = "f1f1f1f1f1f1";

# nix/role/forge/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
users.groups."forge-${meta.id}".gid = 15102;
users.users."forge-${meta.id}" = {isSystemUser = true; uid = 15102; group = "forge-${meta.id}";};

# In the forge service, alongside the settings above
imports = [
  top.self.nixosConfigurations.db1.config.system.services."db-${top.self.idr.meta.roles.database.id}".idr.postgresql.clients.forge.module
];
idr.postgresql-client.forge.replicas.enable = true;
idr.forgejo = {
  postgresqlClient = "forge";
  ha = {user = "forge-${meta.id}"; client = "git"; image = "rbd/forge";};
};
services.storage = {
  imports = [
    top.self.nixosConfigurations.storage-1.config.system.services."ceph-${top.self.idr.meta.roles.storage.id}".idr.ceph.clients.git.module
  ];
  idr.mesh.id = meta.storageId;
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

Back up the whole state directory (`/var/lib/private/forgejo-forge-<role-id>` for
the local example or `/srv/forgejo-forge-<role-id>/data` on RBD) together with the
database and any external object stores. Stop writes across the snapshot,
including takeover on other candidates. Restore them together before
starting a replacement. Preserve the generated signing and encryption
keys, ownership record, token and SSH host keys. Rotate external credentials
by deploying overlapping provider credentials where supported, changing
the secret and then retiring the old credential. For providers accepting
one secret, coordinate the cutover. Replacing an encryption key requires
migrating the data it protects first.

### A single instance outside the mesh

Put Forgejo and its local clients in a [private namespace](../network/README.md#place-a-service).
Clients there can reach `http://127.0.0.1:3000/`. The user, organization and
repository declarations work locally. Envoy gateway grants and automatic
takeover require the mesh.

```nix
# In the forge role on a machine with /persist, in place of the forge service above
idr.network.namespaces."forge-${meta.id}" = {};
system.services."forge-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.forgejo];
  idr.network.join = "forge-${meta.id}";
  idr.dataDirs.default = {path = "/persist/forge-${meta.id}"; requiredMount = "/persist";};
};
```
