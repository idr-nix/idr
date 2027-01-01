## Vaultwarden

[Vaultwarden](https://github.com/dani-garcia/vaultwarden) keeps a team's
passwords. People use the web vault or Bitwarden's apps and browser
extensions with it. Their devices encrypt every item, so the server and its
database never see a password. In this example the vault is at
`https://vault.example.com` and people sign in through the company's
OpenID Connect provider.

### Two candidates, one active server

Enable the same role on two machines. A
[mesh singleton](../mesh/README.md#a-single-active-instance) runs one server.
All data is in a [PostgreSQL cluster](../postgresql/README.md#high-availability).
The other machine takes over within seconds, and people stay signed in. An
[Envoy ingress](../envoy/README.md#gateways) publishes the vault. The `vault`
role declares the mesh ID of its service in its
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/vault/flake-module.nix
idr.meta.roles.vault.vaultId = "aaaaaaaaaaaa";
```

```nix
# nix/role/database/nixos-module.nix, in the db service
idr.postgresql.clients.vault = {
  meshId = top.self.idr.meta.roles.vault.vaultId;
  psk = {sopsFile = ./vault-db.enc.json; key = "psk"; generate.wireguard.psk = true;};
};
```

```nix
# In the vault role
system.services."vault-${meta.id}" = let
  db = top.self.nixosConfigurations.db1.config.system.services."db-${top.self.idr.meta.roles.database.id}";
in {
  imports = [
    top.inputs.idr.modules.service.vaultwarden
    db.idr.postgresql.clients.vault.module
  ];
  idr.mesh = {
    id = meta.vaultId;
    singleton.enable = true;
  };
  idr.envoy.gateways.public = {
    id = top.self.idr.meta.roles.ingress.ingressId;
    psk = {sopsFile = ./edge.enc.json; key = "psk"; generate.wireguard.psk = true;};
    ingress.tlsListeners = ["https"];
  };
  idr.vaultwarden = {
    domain = "https://vault.example.com";
    ingress.gateways = ["public"];
    postgresql.client = "vault";
    signingKey = {
      sopsFile = ./vault.enc.json;
      key = "signing";
      generate.script = ''openssl genrsa 2048 > "$out"'';
      rotate = null;
    };
    settings.ORG_CREATION_USERS = "dana@example.com";
  };
};

# In the ingress service, with HTTPS and a certificate for vault.example.com
imports = [
  top.self.nixosConfigurations.vault1.config.system.services."vault-${top.self.idr.meta.roles.vault.id}".idr.envoy.gateways.public.module
];
```

Run [`idr-rotate-keys --generated`](../../docs/key-rotation.md#generated-secrets)
in the development shell or in CI, commit the encrypted files and deploy the
roles.

Attachments and Sends with files are off. To allow them, set
`attachments.enable = true;` and give every candidate the same shared
directory in
[`idr.dataDirs.default`](../systemd/README.md#data-directories-of-modular-services).

### Sign in with OIDC

Let the server reach the provider and register it there. Here
[Authelia](../authelia/README.md#openid-connect-and-agentgateway) uses the
same ingress as the vault and admits the group `employees`.

```nix
# In the vault service
idr.mesh.peers.${top.self.idr.meta.roles.ingress.ingressId}.names = ["auth.example.com"];
idr.vaultwarden.settings = {
  SSO_ENABLED = true;
  SSO_AUTHORITY = "https://auth.example.com";
  SSO_CLIENT_ID = "vault";
  SSO_CLIENT_SECRET = {
    sopsFile = ./vault.enc.json;
    key = "client";
    generate.password.length = 72;
    rotate = null;
  };
};

# In the ingress service
idr.mesh.peers.${top.self.idr.meta.roles.vault.vaultId}.inbound.https = {
  proto = "tcp";
  port = 443;
};

# In the auth service
idr.authelia.settings.identity_providers.oidc = let
  vault = top.self.nixosConfigurations.vault1.config.system.services."vault-${top.self.idr.meta.roles.vault.id}";
in {
  authorization_policies.employees = {
    default_policy = "deny";
    rules = [{subject = "group:employees"; policy = "two_factor";}];
  };
  lifespans.custom.vault.refresh_token = "30 days";
  clients = [
    (vault.idr.vaultwarden.oidc.autheliaClient // {
      client_name = "Vault";
      client_secret = {sopsFile = ./clients.enc.json; key = "vault-digest";};
      authorization_policy = "employees";
      lifespan = "vault";
    })
  ];
};
```

Run `authelia crypto hash generate pbkdf2 --variant sha512` with the generated
client secret at the prompt and store only its digest on the issuer. For
another provider register
`https://vault.example.com/identity/connect/oidc-signin` and the scopes
`openid email profile offline_access`. It must confirm each address as
verified.

Everybody whom the provider admits can sign in and gets an account. At the
first sign-in they choose a master password, which encrypts their vault.
Neither the provider nor an administrator of the server can recover it.

With `SSO_ENABLED` only the provider can sign people in and decide which
address is theirs. On a server that already has accounts, check whom they
belong to, then set `SSO_SIGNUPS_MATCH_EMAIL = true;` until their owners have
signed in through the provider.

The lifespan above is how long a device can stay unused before its owner
signs in again. Authelia asks for consent at each sign-in. To avoid the
prompt and keep people signed in independently of the provider, set
`SSO_AUTH_ONLY_NOT_SESSION = true;` and `SSO_SCOPES = "email profile";`.

### An organization from the team input

People share items through the collections of an organization. A controller
takes its members and their access from the
[team input](../../docs/team-input.md). Run it on other machines than the
server's, because its account can open everything in the organization.

A person prepares three things once:

1. **The organization.** An owner signs in to the web vault and creates it.
   Its ID is in the address after `organizations/`. Make a second person an
   Owner, so that the organization does not depend on one account.
2. **The controller's account.** Give it an address and an identity at the
   provider. Sign in as it in a private window and choose a long random
   master password. **Settings → Security → Keys → View API key** shows a
   `client_id`, which is `user.` and the account's ID, and the
   `client_secret`. An Owner then invites the account as **Admin** and
   confirms it. Afterwards disable the identity at the provider, as the API
   key does not need it.
3. **The organization's API key.** An Owner copies the `client_secret` from
   the organization's **Settings → Organization info → View API key**.

Put the three secrets into SOPS and declare the members. The role can run on
several machines, of which one works at a time.

```nix
# nix/role/vault-team/flake-module.nix
idr.meta.roles.vault-team.vaultTeamId = "bbbbbbbbbbbb";

# In the vault-team role
system.services."vault-team-${meta.id}" = let
  vault = top.self.nixosConfigurations.vault1.config.system.services."vault-${top.self.idr.meta.roles.vault.id}";
in {
  imports = [top.inputs.idr.modules.service.vaultwarden-organizations];
  idr.mesh = {
    id = meta.vaultTeamId;
    peers.${top.self.idr.meta.roles.ingress.ingressId} = {
      psk = {sopsFile = ./edge.enc.json; key = "psk"; generate.wireguard.psk = true;};
      names = ["vault.example.com"];
    };
  };
  idr.vaultwarden = {
    server = vault.idr.vaultwarden.client;
    account = {
      id = "5b0f4a53-6a5e-4a52-9f0c-3f1c8d7a2b10";
      clientSecret = {sopsFile = ./account.enc.json; key = "api";};
      masterPassword = {sopsFile = ./account.enc.json; key = "master";};
    };
    organizations.acme = {
      id = "1ec760c0-8216-4f21-956e-d98e37aaaacd";
      apiKey = {sopsFile = ./account.enc.json; key = "organization";};
      members.groups = ["employees"];
      accounts.staging-publisher.email = "vault-staging@example.com";
      collections.staging = {
        name = "Staging";
        readers.groups = ["staging-access"];
        managers.groups = ["platform-admins"];
        publishers = ["staging-publisher"];
      };
    };
  };
};

# In the ingress service
imports = [top.self.nixosConfigurations.team1.config.system.services."vault-team-${top.self.idr.meta.roles.vault-team.id}".idr.mesh.peers.${meta.ingressId}.module];
idr.mesh.peers.${top.self.idr.meta.roles.vault-team.vaultTeamId}.inbound.https = {proto = "tcp"; port = 443;};
```

The controller invites the `members` at the `mail` of the team input, creates
the collections and grants access, which `readers`, `editors` and `managers`
have only while they are members. If somebody's `mail` changes, name the
address of their vault account in `addresses`, such as
`organizations.acme.addresses.John = "john@example.com";`. Otherwise the
controller takes the new address for another person and revokes the old
membership.

People and collections that you do not declare stay as they are. In declared
collections the controller replaces what somebody changed by hand for a
declared person. Change a member's role in the web vault, not on the admin
page, which leaves an Admin's access to everything in place.

Once a person has accepted, the controller confirms them, which gives them
the organization's key. This trusts the server: whoever controls it at that
moment could put another key in the person's place. It also relies on the
address, so it happens only where the provider alone decides who holds one,
as set up above. To have an Owner compare the fingerprint and confirm each
person instead, set `organizations.acme.confirm = false;`.

### Publish a login

A web service's own role holds its password and can show it to the readers of
a collection. Publish the secret that the service uses now.

Prepare an account for each role as in step 2 above, but leave the invitation
to the controller. If the server sends mail, open the invitation while signed
in as the account. It can change items in its collection and see nothing else.

```nix
# nix/role/staging/flake-module.nix
idr.meta.roles.staging.stagingLoginId = "cccccccccccc";

# In the staging role, whose module takes pkgs as an argument
idr.secrets."staging-login-${meta.id}" = {
  sopsFile = ./login.enc.json;
  key = "password";
  generate.password.length = 48;
  rotate.interval = "90day";
};
system.services."staging-login-${meta.id}" = let
  vault = top.self.nixosConfigurations.vault1.config.system.services."vault-${top.self.idr.meta.roles.vault.id}";
  team = top.self.nixosConfigurations.team1.config.system.services."vault-team-${top.self.idr.meta.roles.vault-team.id}";
in {
  imports = [top.inputs.idr.modules.service.vaultwarden-publications];
  idr.mesh = {
    id = meta.stagingLoginId;
    peers.${top.self.idr.meta.roles.ingress.ingressId} = {
      psk = {sopsFile = ./edge.enc.json; key = "psk"; generate.wireguard.psk = true;};
      names = ["vault.example.com" "staging.example.com"];
    };
  };
  systemd.service.after = ["staging-${meta.id}.service"];
  idr.vaultwarden = {
    server = vault.idr.vaultwarden.client;
    account = {
      id = "8afb60e7-fb11-4380-a353-4fd6ebaea7d4";
      clientSecret = {sopsFile = ./account.enc.json; key = "api";};
      masterPassword = {sopsFile = ./account.enc.json; key = "master";};
    };
    publications.staging-web = {
      collection = team.idr.vaultwarden.organizations.acme.collections.staging.reference;
      login = {
        name = "Staging website";
        username = "tester";
        password = config.idr.secrets."staging-login-${meta.id}";
        uris = [{uri = "https://staging.example.com";}];
      };
      verify = [
        (toString (pkgs.writers.writeNu "staging-accepts-login" ''
          let password = open --raw $env.LOGIN_PASSWORD_FILE
          http get --user $env.LOGIN_USERNAME --password $password https://staging.example.com/ | ignore
        ''))
      ];
    };
  };
};
```

Give the publisher HTTPS access in the ingress role, as for the controller.

The vault shows the previous password until `verify` succeeds with the new
one. The unit needs `after` only for a service on the same machine.

The publisher replaces what people change in the declared fields. Notes,
other custom fields and attachments are theirs. Leave the custom field
`idr-publication` in place.

Give `editors` and `managers` sparingly. They can also put the item into
another collection that they can change, and the publisher does not see that.

### Rotate a published login

Rotation starts in the repository, not in the vault. Run it regularly in CI,
commit the encrypted files and deploy the machines that use the secret:

```sh
idr-rotate-keys --generated
```

The deployment restarts the service with its new password and then the
publisher. It also succeeds while the vault cannot be reached. The publisher
then tries again.

To replace the password at once, for example because it leaked, run
`idr-rotate-keys --only 'nix/role/staging/login.enc.json#password' --force`
and deploy. A password changed only in the vault does not reach the service.

### People join and leave

To admit somebody, add them to the team input, run `nix flake update team`
and deploy the controller. They sign in to the vault and choose a master
password. If the server sends mail, they also open the invitation. The
controller then confirms them within five minutes.

When somebody leaves a group, the deployment takes the group's collections
from them. When they are no longer among the `members`, it revokes the
membership. The apps drop the items at their next synchronization. If the
person returns, the controller restores the membership with the access that
is declared then, unless a policy of an organization forbids it.

Some steps remain for a person:

- **Rotate the logins that the person could read.** They may have a copy.
- **Disable the account** of somebody who leaves the company on the
  [admin page](#settings-mail-and-the-admin-page). An API key that they made
  works without the provider, also after it has removed them.
- An Owner who leaves can only be removed by another Owner, in the web vault.

### An existing Vaultwarden

Reach a server outside the mesh through an
[Envoy egress](../envoy/README.md#gateways) with uplink DNS and a route to
TCP port 443. A publisher needs the same settings. The egress role imports
`idr.envoy.gateways.outbound.module` of each such service.

```nix
# In the vault-team service, in place of the ingress and the server's `client`
imports = [top.inputs.idr.modules.service.envoy-gateways];
idr.envoy.gateways.outbound = {
  id = top.self.idr.meta.roles.egress.egressId;
  psk = {sopsFile = ./egress.enc.json; key = "psk"; generate.wireguard.psk = true;};
  egress.hosts = ["vault.partner.example:443"];
};
idr.vaultwarden.server.url = "https://vault.partner.example";
```

An Owner then confirms new members in the web vault. Set
`server.verifiesAddresses = true;` only if nobody could ever register an
address there, or change to one, without proof. This goes for the past too: an
old account can belong to somebody else than its address says, and its API
key still works. Review the accounts on the admin page first. On a server
that IDR has taken over, set `organizations.<name>.confirm = false;` until
then.

A member whom you declare becomes managed, whoever invited them, and loses
the membership when the declaration ends. **Access follows the address.**
Where members can change theirs without proof, any of them can take the
address of a declared person who has no account yet, and with it that
person's access. Never vouch for such a server, and turn address changes off
there before you declare anybody (`EMAIL_CHANGE_ALLOWED=false`).

To manage what exists already, set `id` on a collection and `itemId` on a
publication. The publisher overwrites the item's name and declared fields.

Both also run without the mesh. Omit `idr.mesh`, set `idr.network.join` to a
private namespace that [reaches the server](../network/README.md#proxy-individual-sockets)
and run one instance.

### One server without the mesh

For a single mesh instance omit `singleton.enable`. Outside the mesh omit the
ID and join a [private namespace](../network/README.md#place-a-service). This
server keeps its data in SQLite and generates its signing key. A local proxy
in the namespace serves `domain` over HTTPS and forwards to `[::1]:8222`.

```nix
# In the standalone role
idr.network.namespaces."vault-${meta.id}" = {};
system.services."vault-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.vaultwarden];
  idr.network.join = "vault-${meta.id}";
  idr.dataDirs.default = {path = "/persist/vault-${meta.id}"; requiredMount = "/persist";};
  idr.vaultwarden = {
    domain = "https://vault.example.com";
    settings.ADMIN_TOKEN = {sopsFile = ./vault.enc.json; key = "admin"; generate.password.length = 48;};
  };
};
```

Forward WebSocket connections too and set `X-Real-IP` to the client's address.
Open `/admin` with the token, invite the first address and register it in the
web vault. Set `SIGNUPS_ALLOWED = true;` if anybody may register. With OIDC
have the proxy refuse `/identity/accounts/register`, as IDR's gateways do.
Otherwise a stranger can register an address that somebody has invited.

For an external database [let the namespace reach it](../network/README.md#proxy-individual-sockets)
and set `postgresql` to its `host`, `database`, `user` and a `password`
secret, with `sslmode = "verify-full";`. The login must own the schema. For
another database set `settings.DATABASE_URL` as a secret and the matching
`package`, such as `pkgs.vaultwarden-mysql`.

### Settings, mail and the admin page

Write [Vaultwarden's settings](https://github.com/dani-garcia/vaultwarden/blob/1.37.5/.env.template)
under their environment names. Supply passwords, tokens and keys as
[secrets](../secrets/README.md#secrets-in-module-options). This example
sends invitations through a [KumoMTA gateway](../kumomta/README.md#applications)
and serves the admin page at an ingress inside the office, which the `office`
role runs.

```nix
# In the mail service
idr.kumomta.clients.vault = {
  meshId = top.self.idr.meta.roles.vault.vaultId;
  psk = {sopsFile = ./vault-mail.enc.json; key = "psk"; generate.wireguard.psk = true;};
  senders = ["vault@example.com"];
};

# In the vault service, written as {config, ...}: let ... in { ... }
imports = [
  top.self.nixosConfigurations.mail1.config.system.services."mail-${top.self.idr.meta.roles.mail.id}".idr.kumomta.clients.vault.module
];
idr.envoy.gateways.office = {
  id = top.self.idr.meta.roles.office.officeId;
  psk = {sopsFile = ./office.enc.json; key = "psk"; generate.wireguard.psk = true;};
  ingress.tlsListeners = ["https"];
};
idr.vaultwarden = {
  ingress.adminGateways = ["office"];
  settings = {
    ADMIN_TOKEN = {sopsFile = ./vault.enc.json; key = "admin"; generate.password.length = 48;};
    SMTP_HOST = config.idr.kumomta-client.vault.host;
    SMTP_PORT = config.idr.kumomta-client.vault.port;
    SMTP_SECURITY = "off";
    SMTP_FROM = "vault@example.com";
  };
};
```

The mesh encrypts the mail to KumoMTA. For an external server set
`SMTP_SECURITY = "force_tls";`, `SMTP_USERNAME` and an `SMTP_PASSWORD` secret
and reach it through `egress.hosts` of an
[Envoy gateway](../envoy/README.md#gateways).

The office ingress serves the vault and `https://vault.example.com/admin`.
Other gateways refuse the page. Use it to invite people and to disable
accounts. The next start of the server returns to the declared settings, so
make lasting changes in Nix.

Mobile push notifications, breach reports and website icons need hosts on
the internet. List them in `egress.hosts` as well and set
`HTTP_REQUEST_BLOCK_NON_GLOBAL_IPS = false;`, because an egress has a private
address. For icons also set `DISABLE_ICON_DOWNLOAD = false;`.

### Operation

To add a candidate, enable the role on another machine. It needs no data. To
retire one, run `systemctl stop idr-mesh-netns@vault-<role-id>.service` there,
check `systemctl is-active idr-mesh-active@vault-<role-id>.target` on the other
machine and disable the role.

[Back up the database](../postgresql/README.md#backups), or the data
directory of a standalone server. The items in a backup stay encrypted with
their owners' keys. Before an upgrade make a backup, then deploy all
candidates together. To go back, restore the backup before starting the older
version.

[Rotate the mesh PSKs](../../docs/mesh-operations.md#rotate-a-psk) and
`ADMIN_TOKEN` with `idr-rotate-keys --generated`. The others need a hand:

| Secret | Replacement |
|---|---|
| `SSO_CLIENT_SECRET` | Register a second client at the provider with the same redirect URI. Switch `SSO_CLIENT_ID` and the secret together, sign in, then remove the first client. |
| `postgresql.password` | Give a second login the same rights, including ownership of the schema. Switch all candidates to it, then retire the first. |
| `account.clientSecret` | Rotate the key where the web vault shows it, put the new one into SOPS and deploy. Until then the controller or publisher that uses it stops working. |
| `organizations.<name>.apiKey` | The same. Until then the controller still changes what members can access, but **invites and revokes nobody**: whoever leaves keeps their membership and access. |
| `account.masterPassword` | Enable the account's identity at the provider, change the password in the web vault, put it into SOPS and deploy. |
| `signingKey` | Replace it only if it leaked. Point `key` at a new SOPS field, generate it and deploy all candidates together. Everybody has to sign in again, and open invitations become invalid. |

With [monitoring](../../docs/monitoring.md), alerts report a server that
cannot reach its database or the sign-in provider, repeated failed sign-ins,
crashes and repeated restarts. They also report an organization or a login
that does not follow its declaration, an Owner who is no longer declared, and
members who have waited a day for an Owner.
