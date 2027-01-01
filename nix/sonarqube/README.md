## SonarQube Community Build

A scanner in your CI job analyses the main branch and uploads a report.
[SonarQube Community Build](https://docs.sonarsource.com/sonarqube-community-build/analyzing-source-code/analysis-overview)
evaluates the project's quality gate. The job can wait for a passing gate
before deploying. Check the [supported languages](https://docs.sonarsource.com/sonarqube-community-build/analyzing-source-code/languages/overview)
first. Community Build omits pull request analysis and has no built-in
analysers for Nix, Haskell or Nushell. The upstream distribution bundles
analysers under the [Sonar Source-Available License](https://www.sonarsource.com/license/ssal/).

### Two candidates, one active server

Give the `quality` role its own database on a highly available
[PostgreSQL cluster](../postgresql/README.md#high-availability).
Both candidates use the mesh ID that the role declares in its
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/quality/flake-module.nix
idr.meta.roles.quality.qualityId = "aaaaaaaaaaaa";
```

```nix
# nix/role/database/nixos-module.nix, in the db service
idr.postgresql.clients.quality = {
  meshId = top.self.idr.meta.roles.quality.qualityId;
  psk = {sopsFile = ./quality-db.enc.json; key = "psk"; generate.wireguard.psk = true;};
};
```

Enable the same role on two machines meeting the
[Linux requirements](https://docs.sonarsource.com/sonarqube-community-build/server-installation/pre-installation/linux).
Give each its own fast local disk for the search index and logs. Keep the
database, settings, secrets and plugin versions the same on both.

```nix
# In the quality role
disko.devices.zpool.p1.datasets."quality-${meta.id}".type = "zfs_fs";
system.services."quality-${meta.id}" = {config, ...}: let
  db = top.self.nixosConfigurations.db1.config.system.services."db-${top.self.idr.meta.roles.database.id}";
  pg = config.idr.postgresql-client.quality;
in {
  imports = [
    top.inputs.idr.modules.service.sonarqube
    db.idr.postgresql.clients.quality.module
  ];
  idr.mesh = {
    id = meta.qualityId;
    singleton.enable = true;
  };
  idr.dataDirs.default = {path = "/p1/quality-${meta.id}"; requiredMount = true;};
  idr.sonarqube = {
    adminPassword = {
      sopsFile = ./quality.enc.json;
      key = "admin";
      generate.script = ''
        value=$(openssl rand -hex 32)
        printf 'Aa1!%s' "$value" > "$out"
      '';
    };
    settings = {
      "sonar.jdbc.url" = "jdbc:postgresql://${pg.host}:${toString pg.port}/${pg.database}";
      "sonar.jdbc.username" = pg.user;
    };
  };
};
```

The [generator script](../secrets/README.md#run-a-generator-in-ci) satisfies
SonarQube's password policy. For a role in `nix/role/quality`, run
`idr-rotate-keys --only 'nix/role/quality/quality.enc.json#admin'` to issue
the initial password and its successor. Commit the encrypted file and
deploy both candidates before the first promotion.

The [mesh singleton](../mesh/README.md#a-single-active-instance) runs one
server at a time. PostgreSQL holds the projects, settings, analysis queue
and history. Reserve `/p1/quality-<role-id>/data/index` for the search index.
The singleton clears and rebuilds this index on each start, so allow for an
interruption at takeover. The database connection must cross the singleton's
network namespace so the former owner loses access before its replacement
starts. The PostgreSQL client above forwards traffic to the primary over
the mesh.

Use `sonar.properties` keys in `settings` and supply
[secrets](../secrets/README.md#secrets-in-module-options) in place of passwords.
For Oracle, also set `idr.sonarqube.oracleDriver = ./ojdbc.jar;` with
the compatible JDBC driver.
`adminPassword` replaces the factory password on first start. For an existing
database start with the account's current password in the `admin` field.
The UI listens on
loopback at `http://[::1]:9000` inside the service. Only trusted programs
should share that namespace.

### Projects and permissions

Add these settings to the service in the quality role. The active server
applies them and checks for drift every `provision.interval` seconds.
The example creates a private project for the checkout service. Members
of `engineering` can browse the project and its source. The `release` group
can submit analyses.

```nix
# In the quality service
idr.sonarqube.provision = {
  groups.engineering.description = "Developers";
  groups.release.description = "Release managers";
  projects.checkout = {
    name = "Checkout";
    visibility = "private";
    qualityGate = "Sonar way";
    permissions.users.admin = ["user" "admin"];
    permissions.groups = {
      sonar-users = [];
      engineering = ["user" "codeviewer"];
      release = ["scan"];
    };
  };
  qualityGates.Coverage.conditions = [
    {metric = "coverage"; op = "LT"; error = "80";}
  ];
};
```

To require at least 80% coverage, have CI supply a coverage report and
set `qualityGate = "Coverage"`. The provisioner updates conditions by
metric and leaves omitted conditions, gates, groups and projects in place.
The project key is `checkout`. Set `mainBranch` at creation if it differs
from `main`. A scanner can change the project's initial display name.

For an existing login, use `permissions.users.<login>` in the same way as
`permissions.groups.<group>`. Each list replaces that principal's direct
project permissions. The empty list revokes any project grants the default
group `sonar-users` received from a permission template. By default,
unlisted users and groups keep their grants. With `provision.strict = true`,
projects with a `permissions` declaration also lose unlisted direct grants.
The provisioner's own project administrator right, group membership,
global privileges and analysis history stay intact.

Before inviting users, review **Administration → Security → Global
Permissions**. Every new account belongs to `sonar-users`. Remove its
global **Execute Analysis** and **Create Projects** permissions if only
designated users should have these rights.

The provisioner uses the local administrator unless you supply
`provision.token` as a secret containing an administrator's user token.
Give that account the same direct project grants as `admin` above so
it can select quality gates even in strict mode. Omit `provision` to
manage the server yourself.

### Web access and OIDC

This example uses an [Envoy ingress](../envoy/README.md#gateways) that
already serves [Authelia](../authelia/README.md) and has TLS certificates
for both names. The ingress verifies the user's ID token and supplies
[sign-in headers](https://docs.sonarsource.com/sonarqube-community-build/instance-administration/authentication/http-header)
to SonarQube. All ingress replicas share the generated cookie key.
Generate the client secret and its digest as a pair with
[Authelia](../authelia/README.md). Keep the secret on the ingress and the
digest on the issuer.

```nix
# In the quality service
idr.envoy.gateways.public = {
  id = top.self.idr.meta.roles.ingress.ingressId;
  psk = {sopsFile = ./quality-edge.enc.json; key = "psk"; generate.wireguard.psk = true;};
  ingress.tlsListeners = ["https"];
};
idr.sonarqube.ingress = {
  gateways = ["public"];
  domain = "quality.example.com";
  oidc = {
    issuer = "https://auth.example.com";
    clientId = "quality";
    groups = ["engineering" "release"];
    clientSecret = {sopsFile = ./quality-oidc.enc.json; key = "client";};
    cookieSecret = {
      sopsFile = ./quality-oidc.enc.json;
      key = "cookie";
      generate.random.bytes = 32;
      rotate = null;
    };
  };
};

# In the ingress service
imports = [
  top.self.nixosConfigurations.quality1.config.system.services."quality-${top.self.idr.meta.roles.quality.id}".idr.envoy.gateways.public.module
];
```

Register the client with the digest of its secret and restrict access
at the issuer.
Keep `preferred_username` unique and never reassign it. Reserve local
logins such as `admin` for password sign-in. Create the matching groups in
SonarQube before the first login.

```nix
# In the auth service
idr.authelia.settings.identity_providers.oidc = let
  quality = top.self.nixosConfigurations.quality1.config.system.services."quality-${top.self.idr.meta.roles.quality.id}";
in {
  claims_policies.quality.id_token = ["preferred_username" "name" "email" "groups"];
  clients = [
    (quality.idr.sonarqube.ingress.autheliaClient // {
      client_secret = {sopsFile = ./clients.enc.json; key = "quality-digest";};
      claims_policy = "quality";
      authorization_policy = "two_factor";
    })
  ];
};
```

Envoy passes only the named groups from the ID token. Omit `groups` to
manage membership in SonarQube. Membership changes take effect with a
new token and SonarQube's next identity refresh. Use `/oauth/logout`
and start a fresh browser session to sign in again. When removing a
user at the issuer, revoke their tokens in SonarQube too.

For another issuer register
`https://quality.example.com/oauth/callback`. Set `issuerCluster` to
the ingress's trusted cluster for that issuer and use the provider's
`authorizationEndpoint`, `tokenEndpoint` and `jwksUri`.

Omit `oidc` for SonarQube's native sign-in. With your own authenticating
proxy, set `settings."sonar.web.sso.enable" = true;` and allow only the proxy to
reach the server. Strip incoming identity headers and send only verified
claims.

### Scan from any CI system

The job can check out the repository from [Forgejo](../forgejo/README.md)
or another Git host. The scanner needs access to SonarQube. The server
needs no Git credentials. For a runner on the mesh, give it a separate
endpoint that accepts scanner tokens.

```nix
# nix/role/runner/flake-module.nix
idr.meta.roles.runner.runnerId = "bbbbbbbbbbbb";

# In the quality service
idr.sonarqube.scanners.checkout = {
  meshId = top.self.idr.meta.roles.runner.runnerId;
  psk = {sopsFile = ./quality-ci.enc.json; key = "psk"; generate.wireguard.psk = true;};
};

# In the runner role
system.services."runner-${meta.id}" = {config, ...}: let
  quality = top.self.nixosConfigurations.quality1.config.system.services."quality-${top.self.idr.meta.roles.quality.id}";
in {
  imports = [quality.idr.sonarqube.scanners.checkout.module];
  idr.mesh.id = meta.runnerId;
  systemd.service.environment.SONAR_HOST_URL = config.idr.sonarqube-scanner.checkout.url;
  # ... the runner process
};
```

From **My Account → Security**, a release manager generates a
[project analysis token](https://docs.sonarsource.com/sonarqube-community-build/user-guide/managing-tokens)
for `checkout`. Give trusted jobs the runner's `SONAR_HOST_URL` and pass
`SONAR_TOKEN` through the CI secret store. For an external runner, set
`SONAR_HOST_URL` to a private scanner endpoint that strips identity
headers and passes the token through.

With Forgejo, declare both values in the repository's
[Actions secrets and variables](../forgejo/README.md#actions-secrets-and-variables).
To share one URL across all local [Forgejo Runner](../forgejo-runner/README.md)
jobs, set `idr.forgejo-runner.settings.runner.envs.SONAR_HOST_URL`
instead of the repository variable.

Commit `sonar-project.properties` at the repository root.

```properties
sonar.projectKey=checkout
sonar.sources=src
sonar.scanner.skipJreProvisioning=true
sonar.qualitygate.wait=true
```

On pushes to the main branch, check out the full Git history, build and
test the project, then run `sonar-scanner` from `pkgs.sonar-scanner-cli`
at the repository root. This uses the scanner package's Java runtime.
The [quality gate](https://docs.sonarsource.com/sonarqube-community-build/analyzing-source-code/ci-integration/overview)
now determines whether the job succeeds. To rotate the token, issue another
one, switch the job and verify a scan before revoking the old token.

### One server with an external database

For one server on the mesh omit `singleton.enable`. Outside the mesh, omit
the ID or set `idr.mesh.enable = false` and choose a private
[network namespace](../network/README.md#place-a-service). The example
assumes a proxy in that namespace forwards port 5432 to a dedicated
[PostgreSQL database](https://docs.sonarsource.com/sonarqube-community-build/server-installation/installing-the-database)
owned by `quality`.

```nix
# In the local role
idr.network.namespaces."quality-${meta.id}" = {};
system.services."quality-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.sonarqube];
  idr.network.join = "quality-${meta.id}";
  idr.dataDirs.default = {path = "/persist/quality-${meta.id}"; requiredMount = "/persist";};
  idr.sonarqube = {
    adminPassword = {
      sopsFile = ./quality.enc.json;
      key = "admin";
      generate.script = ''
        value=$(openssl rand -hex 32)
        printf 'Aa1!%s' "$value" > "$out"
      '';
    };
    settings = {
      "sonar.jdbc.url" = "jdbc:postgresql://localhost:5432/quality";
      "sonar.jdbc.username" = "quality";
      "sonar.jdbc.password" = {sopsFile = ./external-db.enc.json; key = "db-password";};
    };
  };
};
```

### Maintenance

To add a standby, start another machine with the same role and its own disk.
To replace a candidate, add its replacement first. Check ownership with
`systemctl is-active idr-mesh-active@quality-<role-id>.target`, stop
`idr-mesh-netns@quality-<role-id>.service` on the retiring machine and verify
that the service runs elsewhere before disabling that role.

With [monitoring](../../docs/monitoring.md), alerts cover component
health, queued analyses, index disk pressure, database latency and slow
or failed provisioning. Check
`journalctl -u quality-<role-id> -u quality-<role-id>-provision` on the active
machine.

Rotate the generated administrator password with
[`idr-rotate-keys --generated`](../../docs/key-rotation.md#generated-secrets).
Deploy all candidates within 48 hours of promotion. The active server
updates the password over its local API without restarting. The old
password stops working and the administrator must sign in again. A
standby that takes over before its deployment uses its prepared password
if the former owner has already promoted it. Avoid forced rotation,
which discards that overlap.

For a manually supplied password, change it in SonarQube first, then
deploy the new `adminPassword` to all candidates. For an external database,
prepare a second login with the same access before switching SonarQube
to it. Changing JDBC settings restarts the server. Retire the old login
after all candidates have switched and verified database access.

To rotate an OIDC secret,
register a second client with the same callback and a fresh secret.
Wait until every issuer accepts it, switch the ingress to the new ID
and secret, then retire the previous client after verifying login on
every ingress. Changing the cookie key signs users out. Rotate the
[mesh PSKs](../../docs/mesh-operations.md#rotate-a-psk) independently.

Before an [upgrade](https://docs.sonarsource.com/sonarqube-community-build/server-update-and-maintenance/update/update),
check the new version supports the JARs in `plugins`. Only declared
plugins persist across restarts. Allow enough time for migration and
reindexing with `systemd.service.serviceConfig.TimeoutStartSec` and
`idr.mesh.singleton.healthTimeoutSeconds`.

1. Stop scans, take all standbys out of rotation and back up the database.
2. Upgrade the active machine. If the journal asks for a migration during
   startup, open `/setup` on its loopback listener or run this on the
   active machine as root.

   ```sh
   nsenter --net=/run/idr-mesh-netns/quality-<role-id>/namespace \
     curl -fsS -g --noproxy '*' -X POST 'http://[::1]:9000/api/system/migrate_db'
   ```

3. Wait for `quality-<role-id>.service` to start and verify the UI. Upgrade
   the remaining candidates before returning them to rotation.
