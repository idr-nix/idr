## GoAlert

[GoAlert](https://goalert.me/) pages the person covering a shift. In this
example, [Alertmanager](../alertmanager/README.md) sends a checkout alert
to GoAlert. If nobody acknowledges it within five minutes, GoAlert pages
the backup. Acknowledging stops escalation. The alert stays open until
Alertmanager reports recovery or someone closes it.

### Two candidates, one active server

Enable the same role on two machines. The [mesh singleton](../mesh/README.md#a-single-active-instance)
runs one copy of the notification engine and UI. Give both candidates
the same encryption key and a dedicated database on a highly available
[PostgreSQL cluster](../postgresql/README.md#high-availability).
GoAlert needs `pgcrypto` and [recommends PostgreSQL 17 or newer](https://github.com/target/goalert/blob/v0.35.0/docs/getting-started.md#database)
for new installations.

The example sends notifications through a [KumoMTA gateway](../kumomta/README.md#applications)
and serves the UI through an [Envoy ingress](../envoy/README.md#gateways).
The role declares GoAlert's mesh ID in its [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/oncall/flake-module.nix
idr.meta.roles.oncall.oncallId = "3e3e3e3e3e3e";
```

```nix
# nix/role/database/nixos-module.nix, in the db service
idr.postgresql = {
  clients.oncall = {
    meshId = top.self.idr.meta.roles.oncall.oncallId;
    psk = {sopsFile = ./oncall-db.enc.json; key = "psk"; generate.wireguard.psk = true;};
  };
  databases.oncall.extensions = ["pgcrypto"];
};

# nix/role/mail/nixos-module.nix, in the mail service
idr.kumomta.clients.oncall = {
  meshId = top.self.idr.meta.roles.oncall.oncallId;
  psk = {sopsFile = ./oncall-mail.enc.json; key = "psk"; generate.wireguard.psk = true;};
  senders = ["oncall@example.com"];
};
```

```nix
# In the oncall role
system.services."oncall-${meta.id}" = {config, ...}: let
  db = top.self.nixosConfigurations.db1.config.system.services."db-${top.self.idr.meta.roles.database.id}";
  mail = top.self.nixosConfigurations.mail1.config.system.services."mail-${top.self.idr.meta.roles.mail.id}";
  smtp = config.idr.kumomta-client.oncall;
in {
  imports = [
    top.inputs.idr.modules.service.goalert
    db.idr.postgresql.clients.oncall.module
    mail.idr.kumomta.clients.oncall.module
  ];
  idr.mesh = {
    id = meta.oncallId;
    singleton.enable = true;
  };
  idr.envoy.gateways.public = {
    id = top.self.idr.meta.roles.ingress.ingressId;
    psk = {sopsFile = ./edge.enc.json; key = "psk"; generate.wireguard.psk = true;};
    ingress.tlsListeners = ["https"];
  };
  idr.goalert = {
    publicUrl = "https://oncall.example.com";
    ingress.gateways = ["public"];
    postgresql.client = "oncall";
    dataEncryptionKey = {
      sopsFile = ./oncall.enc.json;
      key = "data";
      generate.random = {bytes = 32; encoding = "hex";};
      rotate = null;
    };
    admin = {
      user = "admin";
      email = "admin@example.com";
      password = {
        sopsFile = ./oncall.enc.json;
        key = "initial-password";
        generate.password.length = 48;
        rotate = null;
      };
    };
    settings.SMTP = {
      Enable = true;
      From = "oncall@example.com";
      Address = "${smtp.host}:${toString smtp.port}";
      DisableTLS = true;
    };
  };
};

# In the ingress service, with HTTPS and a certificate for oncall.example.com
imports = [
  top.self.nixosConfigurations.oncall1.config.system.services."oncall-${top.self.idr.meta.roles.oncall.id}".idr.envoy.gateways.public.module
];
```

Keep each shared PSK in its own [SOPS file](../secrets/README.md#generate-a-sops-value).
Run [`idr-rotate-keys --initialize`](../../docs/key-rotation.md#generated-secrets),
commit the encrypted files and deploy. Sign in at `publicUrl` as `admin`.
GoAlert uses the initial password only when creating the first account.
Change it afterwards in the UI.

Use GoAlert's `set-config` field names in `settings`. The active server
loads changes without restarting. Omitted settings keep their values in
PostgreSQL. Disable an integration explicitly with its `Enable` field.
Avoid concurrent edits in **Admin → Config** during a deployment.
Pass additional server flags without leading dashes in `flags`.
For example, extra API servers use `flags.api-only = true;` and omit
`admin`, `settings` and `provision`. Keep the same database, public URL
and data key. An API-only server does not process schedules or notifications.

The mesh encrypts SMTP to KumoMTA. For an external SMTP server omit the
mail client import, use `Address = "smtp.example.com:465";`, keep TLS on
and supply `Username` and a [password secret](../secrets/README.md#secrets-in-module-options).
Grant access to that hostname and port through an Envoy egress. Use the
same pattern for other external providers.

### Sign in with OIDC

For team sign-in, add an [OpenID Connect provider](https://github.com/target/goalert/blob/v0.35.0/docs/getting-started.md#openid-connect-authentication-oidc).
`NewUsers` lets anyone admitted to this client create a GoAlert profile.
Limit access at the issuer. Here [Authelia](../authelia/README.md) uses
the same ingress as GoAlert.

```nix
# In the oncall service
idr.mesh.peers.${top.self.idr.meta.roles.ingress.ingressId}.names = ["auth.example.com"];
idr.secrets.oidc = {
  sopsFile = ./oidc.enc.json;
  key = "client";
  generate.password.length = 72;
  rotate = null;
};
idr.goalert.settings.OIDC = {
  Enable = true;
  NewUsers = true;
  IssuerURL = "https://auth.example.com";
  ClientID = "goalert";
  ClientSecret = config.idr.secrets.oidc;
};

# In the ingress service
idr.mesh.peers.${top.self.idr.meta.roles.oncall.oncallId}.inbound.https = {
  proto = "tcp";
  port = 443;
};

# In the auth service
idr.authelia.settings.identity_providers.oidc = {
  claims_policies.goalert.id_token = ["name" "email" "email_verified"];
  authorization_policies.responders = {
    default_policy = "deny";
    rules = [{subject = "group:responders"; policy = "two_factor";}];
  };
  clients = let
    oncall = top.self.nixosConfigurations.oncall1.config.system.services."oncall-${top.self.idr.meta.roles.oncall.id}";
  in [
    (oncall.idr.goalert.oidc.autheliaClient // {
      client_secret = {sopsFile = ./clients.enc.json; key = "goalert-digest";};
      claims_policy = "goalert";
      authorization_policy = "responders";
    })
  ];
};
```

Run `authelia crypto hash generate pbkdf2 --variant sha512` with the generated
client secret at the prompt. Store only its digest on the issuer. For another
provider register `https://oncall.example.com/api/v2/identity/providers/oidc/callback`
and request the `openid profile email` scopes.

### Arrange on-call coverage

1. Have each responder sign in, verify a contact method under
   [Profile](https://goalert.me/docs/goalert-features/profile/) and create
   an immediate notification rule for it.
2. Create a weekly [rotation](https://goalert.me/docs/goalert-features/rotations/)
   with a time zone and a handoff day and time. Add the primary responders.
3. Create the [schedule](https://goalert.me/docs/goalert-features/schedules/)
   `Primary`. Assign that rotation, remove any unintended assignment to the
   creator and check the final calendar. Use an override to cover a shift.

Manage services and [escalation policies](https://goalert.me/docs/goalert-features/escalation-policies/)
in the UI or declare them. For declarations, get the GraphQL document for
the installed module.

```sh
nix eval --raw .#nixosConfigurations.oncall1.config.system.services.oncall-<role-id>.idr.goalert.provisionQuery
```

In **Admin → API Keys**, create a key with the **User** role and that
query. Save the token in SOPS when GoAlert displays it. Open the backup
responder's profile in **Users** and copy the ID after `/users/` in the
URL into `userIDs`.

```nix
# In the oncall service
idr.goalert.provision = {
  apiKey = {sopsFile = ./oncall.enc.json; key = "provision";};
  services.checkout = {
    description = "Checkout API";
    escalationPolicy = "ops";
  };
  escalationPolicies.ops = {
    repeat = 1;
    steps = [
      {delayMinutes = 5; schedules = ["Primary"];}
      {delayMinutes = 10; userIDs = ["364c743d-a5bd-4d74-b31c-cc3544529907"];}
    ];
  };
};
```

If the backup does not acknowledge within ten minutes, GoAlert repeats
the policy once. Select `schedules` or `rotations` by name. For other
destinations use GraphQL `DestinationInput` records in `actions`.

IDR matches services and policies by name, ignoring case. Setting `steps`
replaces the whole ordered list. Omit it to leave existing steps alone.
IDR checks for drift every five minutes by default and leaves omitted
policies and services in place. The team can change shifts without deploying.

### Route alerts from Alertmanager

Under **Services → checkout → Integration Keys**, add a
[Prometheus Alertmanager key](https://goalert.me/docs/alerting/alerting-from-prometheus/).
Store only the value after `?token=` on the Alertmanager machines. Add this
route ahead of the [existing pager route](../alertmanager/README.md#three-replicas).
The role `checkout` runs the service of that name.

```nix
# In the oncall service
idr.goalert.alertmanagers.checkout = {
  meshId = top.self.idr.meta.roles.alerting.alertmanagerId;
  psk = {sopsFile = ./alerting.enc.json; key = "psk"; generate.wireguard.psk = true;};
};
```

```nix
# In the imports of the alertmanager service
({config, lib, ...}: let
  oncall = top.self.nixosConfigurations.oncall1.config.system.services."oncall-${top.self.idr.meta.roles.oncall.id}";
in {
  imports = [oncall.idr.goalert.alertmanagers.checkout.module];
  idr.alertmanager.settings = {
    route.routes = lib.mkBefore [{
      matchers = [''severity="page"'' ''source="checkout-${top.self.idr.meta.roles.checkout.id}"''];
      group_by = ["alertname" "instance"];
      receiver = "checkout";
    }];
    receivers = [{
      name = "checkout";
      webhook_configs = [{
        url = config.idr.goalert-alertmanager.checkout.endpoint;
        send_resolved = true;
        http_config.authorization.credentials_file = {
          sopsFile = ./checkout.enc.json;
          key = "token";
        };
      }];
    }];
  };
})
```

The private endpoint accepts only the Alertmanager webhook. Give each
alert group a distinct, stable summary. GoAlert uses the summary within
the service to match repeat and resolved notifications. Send a test
alert, acknowledge it and check that the backup receives no escalation.
Send the corresponding resolution and verify that it closes.

### One server without the mesh

For one mesh instance omit `singleton.enable`. Outside the mesh omit the
ID and join a [private namespace](../network/README.md#place-a-service).
Here a proxy in that namespace reaches an existing PostgreSQL database
and an HTTPS proxy for `publicUrl` forwards to `[::1]:8081`. Keep any URL
prefix when forwarding requests.

```nix
# In the oncall role, in place of the oncall service above
idr.network.namespaces."oncall-${meta.id}" = {};
system.services."oncall-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.goalert];
  idr.network.join = "oncall-${meta.id}";
  idr.goalert = {
    publicUrl = "https://oncall.example.com";
    dataEncryptionKey = {sopsFile = ./oncall.enc.json; key = "data";};
    postgresql = {
      host = "db.internal";
      database = "oncall";
      user = "oncall";
      sslmode = "verify-full";
      sslrootcert = ./db-ca.crt;
      password = {sopsFile = ./db.enc.json; key = "password";};
    };
  };
};
```

Omit `sslrootcert` if the system trust bundle includes the database CA.
For an external database on the mesh use this `postgresql` block in place
of the client import and `postgresql.client`. Give the egress access to
the database on TCP 5432. The login needs schema ownership and a direct
writer connection for migrations. For an existing connection URL use
`flags.db-url` with a secret instead of `postgresql` and omit `admin`.
When changing a password, prepare another login with the same database
rights, including ownership for migrations. Switch all candidates to it
before retiring the old login.

### Operation and rotation

To add a standby, start another machine with the same role. Replace one by
adding its successor first. Stop `idr-mesh-netns@oncall-<role-id>.service`
on the retiring machine and check
`systemctl is-active idr-mesh-active@oncall-<role-id>.target` on the new
owner before disabling the old role. Allow a brief interruption at
takeover. Keep PostgreSQL and the matching encryption key together when
backing up or restoring.

For a data key change, back up the database first.

1. Generate a fresh key in a separate SOPS field as in the first example.
   Set `dataEncryptionKeyOld` to this new key on every candidate and deploy.
   Wait until every machine has both keys.
2. Swap `dataEncryptionKey` and `dataEncryptionKeyOld`. Deploy again and
   confirm all servers now write with the new key.
3. In **Admin → Maintenance**, run **Re-Encrypt Data**. After it succeeds
   remove `dataEncryptionKeyOld` and deploy. Keep the old key available for
   older backups.

Rotate [mesh PSKs](../../docs/mesh-operations.md#rotate-a-psk) with
`idr-rotate-keys --generated`. Before the provisioning key expires or
an update changes `provisionQuery`, issue a second key for the target
query. For the Alertmanager token create a second integration key for
the same service. Deploy the replacement
to all consumers and verify the corresponding operation before revoking
the old key. Rotate OIDC with a second client ID and secret. Register it
first with the same redirect URI and verify the new login before retiring
the prior client.

With [monitoring](../../docs/monitoring.md), the collector scrapes
GoAlert's metrics on `[::1]:2112`. Use `flags.listen-prometheus` to choose
another loopback port or set it to `""` to disable the scrape. Route
alerts about stalled notification cycles, send errors and provisioning
failures to an independent receiver so the team can hear about a
GoAlert outage.
