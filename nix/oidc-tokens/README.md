## OIDC tokens

Some services, such as a [binary cache](../niks3/README.md), identify their
callers by OpenID Connect tokens. Such a service takes a token from a
machine or a workload, and from a developer. A machine or a workload gets
the token as a client of its own, or for a user who confirms it once. A
developer logs in with a browser.

### A machine's token

`modules.nixos.oidc-tokens` gets each token from its issuer, without a user's
login, and keeps it current in files:

```nix
# nix/role/ci/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.ci;
  cfg = config.idr.roles.${meta.name};
  token = config.idr.oidc-tokens."ci-${meta.id}";
in {
  imports = [top.inputs.idr.modules.nixos.oidc-tokens];
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the CI runner";

  config = lib.mkIf cfg.enable {
    idr.oidc-tokens."ci-${meta.id}" = {
      issuer = "https://auth.example.com";
      clientId = "ci-1";
      clientSecret = {sopsFile = ./secrets.enc.json; key = "oidc_client_secret";};
      files = {
        # The token alone.
        token.template = "$ACCESS_TOKEN";
        # For Nix, which sends a binary cache its token from a netrc file.
        netrc.template = "machine cache.example.com login ci-1 password $ACCESS_TOKEN";
        # What a program prints.
        credentials.exec = pkgs.writers.writeNu "credentials" ''
          {token: $env.ACCESS_TOKEN, expires_at: ($env.EXPIRES_AT | into datetime --format "%s" | format date "%+")} | to json
        '';
      };
    };
    nix.settings.netrc-file = token.files.netrc.path;
  };
}
```

A file is its `template`, in which `$ACCESS_TOKEN` is the token, or the
output of its `exec`. That program finds the token in the variable
`ACCESS_TOKEN` of its environment, and with it `EXPIRES_AT`, in seconds since
1970, `CLIENT_ID` and `ISSUER`. `parameters` adds fields to the request for
the tokens, such as `audience`, where the issuer takes them.

With IDR's preset, use a [transparent proxy](../network/README.md#proxy-individual-sockets)
in root for the issuer's name, or give `proxy` the environment secret from an
[Envoy grant](../envoy/README.md#share-a-grant-with-local-programs).

`config.idr.oidc-tokens.<name>.files.<file>` is a
[secret](../secrets/README.md#use-a-secret): give it to an option that takes
one, or its `path` to an application. Root and the token's `group` read the
files. A separate writer group lets the token service replace them. Both
use the [private group range](../private-groups/README.md). Renewals keep
the same groups. Removing an output deletes that file. Removing the token
declaration retires its groups and removes its published directory under
`/run`.

The content changes with every token.

- An application that reads its file at each use needs nothing more, as Nix
  with its netrc file.
- One that reads the file again on a reload follows the file's
  `reloadTarget`, and one that reads it only when it starts lists its
  `restartTarget` in `idr.secrets-restarts`, as for any
  [secret](../secrets/README.md#connect-a-service). With each token, the
  service reloads the target. It also restarts the listed services that
  began to start before the token. A unit that loads the file as a systemd
  credential has its copy from its start.

At the issuer, register a confidential client for the machine, with the
client credentials grant and its secret presented by HTTP Basic
authentication. The services that take the token usually need it signed, with
the audience they expect. In [Authelia](../authelia/README.md#openid-connect-and-agentgateway),
which keeps the digest of the client's secret:

```nix
# nix/role/auth/nixos-module.nix, in the auth service, written as {config, ...}: { ... }
idr.secrets.ci-client-digest = {sopsFile = ./authelia.enc.json; key = "ci_digest";};
idr.authelia.settings.identity_providers.oidc.clients = [{
  client_id = "ci-1";
  client_secret = config.idr.secrets.ci-client-digest;
  grant_types = ["client_credentials"];
  audience = ["cache"];
  requested_audience_mode = "implicit";
  access_token_signed_response_alg = "RS256";
  token_endpoint_auth_method = "client_secret_basic";
}];
```

The service `idr-oidc-token-<name>` gets the next token when two thirds of
the current one's life have passed, as the issuer's `expires_in` tells it, or
of a user's ID token's if that ends earlier.
While the issuer does not answer, it tries again every ten seconds and the
files keep the last token. A deployment that changes the client's secret
restarts the service; the files stay meanwhile.

### A workload's token

A workload gets a token of its own with
`modules.service.oidc-tokens`. This module takes the same options as
`modules.nixos.oidc-tokens`, with `egress` in place of `proxy`. The
workload's machine imports `modules.nixos.oidc-tokens`:

```nix
# nix/role/farm/nixos-module.nix, with top.inputs.idr.modules.nixos.oidc-tokens among its imports
config = lib.mkIf cfg.enable {
  system.services."farm-node-${meta.id}" = {config, ...}: {
    imports = with top.inputs.idr.modules.service; [nix-grpc-store oidc-tokens];
    idr.envoy.gateways.outbound = {
      id = top.self.idr.meta.roles.egress.egressId;
      psk = {sopsFile = ./outbound-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
    };
    idr.oidc-tokens.niks3 = {
      issuer = "https://auth.example.com";
      clientId = "farm-ci";
      clientSecret = {sopsFile = ./secrets.enc.json; key = "oidc-client-secret";};
      egress = "outbound";
      files.token.template = "$ACCESS_TOKEN";
    };
    idr.nix-grpc-store.niks3.tokenFile = config.idr.oidc-tokens.niks3.files.token;
    # The store's other settings.
  };
};
```

The unit `<service>-oidc-token-<name>`, here
`farm-node-<role-id>-oidc-token-niks3`, runs in the workload's network, with
the workload's names. Only this unit reads the client's secret. It reaches the
issuer as the workload's other programs do:

- outside the mesh, through an issuer in the workload's
  [network namespace](../network/README.md). Omit `egress`.
- by a [mesh](../mesh/README.md) peer's `names`, as for an issuer behind the
  mesh's ingress.
- through the egress of the [gateway](../envoy/README.md#gateways) that
  `egress` names. The egress role imports that gateway's `module`, and the
  egress forwards connections to the issuer's host.

The workload's main unit starts when the token's unit is ready. That unit is
ready when the files hold a token, or when it asks a user to log in. It has
one minute from its start to become ready. If it is not ready in time,
the main unit starts without a valid token. The main unit then restarts when the
token comes, if it lists the `restartTarget`.

A restart of the workload, also in a deployment, keeps the token in its files
until its renewal is due, unless the token's settings changed.

The files are secrets of the workload. The workload's programs that read
them join the token's `group`. nix-grpc-store does this by itself. The
programs follow the files as on a machine, with the workload's
`idr.secrets-restarts`.

### A user's token on a machine

With `grant = "device_code"`, the tokens are a user's, on a workstation or on
a machine that acts for someone. The service asks the issuer for a code and
shows it in its status, which every user of the machine reads:

```sh
systemctl status idr-oidc-token-alice
```

```
Status: "Confirm the code BWWMLPXW at https://auth.example.com/consent/openid/device-authorization?user_code=BWWMLPXW"
```

The user opens the address in a browser on any device, signs in there as the
issuer's policy requires, a second factor included, and confirms the code.
From then on the service gets the next tokens itself, with the refresh token
that it keeps, also over a reboot. It shows a new code when the issuer no
longer takes that one, and after a deployment that changes `issuer`,
`clientId` or `parameters`.

```nix
# nix/machine/workstation/nixos-module.nix, with top.inputs.idr.modules.nixos.oidc-tokens among its imports
idr.oidc-tokens.alice = {
  issuer = "https://auth.example.com";
  clientId = "cache";
  grant = "device_code";
  # The scope offline_access asks for the refresh token.
  parameters.scope = "openid offline_access profile groups";
  # Whoever confirms the code is the user that the machine acts for.
  claims.preferred_username = "alice";
  files.netrc.template = "machine cache.example.com login alice password $ID_TOKEN";
};
nix.settings.netrc-file = config.idr.oidc-tokens.alice.files.netrc.path;
```

In a template, `$ID_TOKEN` is the user's ID token beside `$ACCESS_TOKEN`, and
a program finds it as `ID_TOKEN`. With `claims`, the service takes only a
login whose ID token has these, and asks again after anyone else's: every
user of the machine reads the code, and the machine acts for whoever confirms
it.

The issuer has a public client with the device code and refresh token grants,
whose ID tokens have the claims that the machine expects. An ID token names
its client as its audience, so this is the client that the service which takes
the token expects: here the cache's. Its refresh tokens decide how long the
machine may be off before it asks again: in Authelia 90 minutes after each
renewal, unless the client gets more.

```nix
# nix/role/auth/nixos-module.nix, in the auth service
idr.authelia.settings.identity_providers.oidc = {
  lifespans.custom.cache.refresh_token = "30 days";
  claims_policies.cache.id_token = ["preferred_username" "groups"];
  clients = [{
    client_id = "cache";
    public = true;
    lifespan = "cache";
    claims_policy = "cache";
    grant_types = ["urn:ietf:params:oauth:grant-type:device_code" "refresh_token"];
    scopes = ["openid" "offline_access" "profile" "groups"];
    token_endpoint_auth_method = "none";
  }];
};
```

### Monitor renewals

Route the journal to [Loki](../loki/README.md#rules-and-alerts). The
machine's tokens use the source `idr-oidc-tokens`. A workload's tokens
use the workload's source. Alerts identify the machine, source and
renewal unit.

`IdrOidcTokenFailing` warns after three minutes of repeated failures to
obtain a token or write its files. It clears when the unit reports
success or two minutes pass without a failure.

For a reminder when a device login awaits confirmation for two minutes,
enable `IdrOidcLoginPending` on either source or both. A rule covers all
machines sending that source to the same Loki tenant.

```nix
# In the farm role, with tokens on the machine and in the farm-node service
config = lib.mkIf cfg.enable (let
  reminder.idr-oidc-logins.rules.IdrOidcLoginPending.enable = true;
in {
  idr.telemetry.sources.idr-oidc-tokens.alerts = reminder;
  system.services."farm-node-${meta.id}".idr.telemetry.alerts = reminder;
});
```

Read the current code and address with `systemctl status` on the named
unit. The reminder covers the first login and later sign-ins. Loki
looks back 35 minutes for the latest prompt or its outcome.

### Log in as a developer

A developer logs in at the issuer with `idr-oidc-login`, a package of IDR's
flake for Linux and macOS. By default it gives Nix the ID token for a host,
such as a [binary cache](../niks3/README.md#log-in-to-read):

```sh
idr-oidc-login --issuer https://auth.example.com --client-id cache --scope groups --host cache.example.com
```

The command prints the address of the issuer's login page and opens it in a
browser. The issuer asks there for what its policy for the client requires, a
second factor included. After the login, the issuer sends the browser to
`http://127.0.0.1:18581/callback`, where the command waits. A browser that
cannot open that page, on another machine or behind a firewall, still shows
its address: paste it into the command.

With `--device`, the command prints an address and a code instead, for a
browser on any device: the developer signs in there and confirms the code,
and the command waits for that. The issuer's client needs the device code
grant for it; in Authelia, the client's `grant_types` are
`["authorization_code" "urn:ietf:params:oauth:grant-type:device_code"]`.

The command then writes the ID token, as the password of the host, to
`~/.config/nix/netrc`, or to the file that `--netrc-file` names, and keeps the
entries of other hosts. With `--json` in place of `--host`, it prints the
tokens for another program instead:

```sh
idr-oidc-login --issuer https://auth.example.com --client-id farm --parameter audience=farm --json
```

```json
{"issuer":"https://auth.example.com","client_id":"farm","id_token":"eyJhbGciOi...","id_token_expires_at":1765314000,"access_token":"authelia_at_...","expires_at":1765289400}
```

The times are in seconds since 1970, and `expires_at`, the access token's, is
`null` when the issuer does not tell it. `--scope` asks for a scope besides
`openid`, and `--parameter` adds a field to the authorization request.

The login lasts as long as the issuer makes the client's tokens; log in again
after that. The issuer has a public client with the redirect URI above, with
PKCE.
