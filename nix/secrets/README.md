## Runtime secrets

IDR uses [sops-nix](https://github.com/Mic92/sops-nix) to read encrypted secrets
and can generate configuration files from them at runtime.

Avoid making service startup depend on external provisioning. For example, issue
and renew certificates in a controlled environment such as CI, and store the
certificates and private keys in SOPS. Production and local VMs can then use the
same certificates without requiring issuance at boot.

The examples below belong in a role or machine's NixOS configuration, with
`config` and `pkgs` available as module arguments.

### Read a SOPS secret

First, create an encrypted file and grant access as described in
[role secrets](../../docs/mk-role.md).

For example, to read `api_token` from an adjacent `secrets.enc.json`:

```nix
idr.secrets.api-token = {
  sopsFile = ./secrets.enc.json;
  key = "api_token";
};
```

`key` defaults to the source name; `key = ""` reads the whole file. Keys of
YAML and JSON files need no `format`. Set it for binary, dotenv and ini files,
and to `"json"` to get a whole JSON file as JSON. Binary, dotenv and ini
sources give the whole file, whatever `key` says. All sources of a machine
that read one file must give the same `format`.

For a SOPS source, `path` changes the runtime file location, and `restartUnits`
and `reloadUnits` add systemd units to notify when the secret changes.

### Keep the previous value during rotation

For a service that accepts two passwords, give it the current password
and a second secret with `previousOf`. This modular service reads two
systemd credentials.

```nix
system.services.gateway = {config, ...}: let
  inherit (config.idr.secrets) password previous;
in {
  idr.secrets = {
    password = {sopsFile = ./gateway.enc.json; key = "password";};
    previous = {
      previousOf = password;
      retainFor = 86400;
    };
  };
  idr.secrets-restarts = [password.restartTarget previous.restartTarget];
  systemd.service.serviceConfig.LoadCredential = [
    "password:${password.path}"
    "previous:${previous.path}"
  ];
};
```

Initially both files hold the current value. Change only the current
password and deploy once. Each machine keeps its last value for
`retainFor` seconds from the change, one day by default. When the time
is up, the second file matches the current one again. Its reload and
restart targets follow changes to that file. Redeploying unchanged
bytes leaves the deadline alone. A new `retainFor` applies to the next
rotation.

Another rotation, including a rollback, replaces the oldest value.
Wait until all users have switched before rotating again. A newly
provisioned machine starts with only the current value.

`previousOf` takes a secret or a source, including a generated one.
Passing its source to another project carries the recipe. Each machine
keeps its own history under `/var/lib/nixos/idr-secret-history`. This
root-only file contains the current and any retained value without
encryption. Protect that directory and its backups like the secrets
themselves. IDR preserves it across root resets.

With [telemetry](../telemetry/README.md), the `idr-secrets` source reports
how many files each phase handles and its elapsed and CPU time. The
`idr-secret-history` LogQL rules flag repeated failures and phases over
10 seconds or one CPU second, excluding the wait for expiry.

### Generate files from secrets

To generate a file, list its input secrets under `secrets`. They can
be read from SOPS or generated themselves.

For example, expose `api-token` as `TOKEN` and use it in a template:

```nix
idr.secrets.auth-header = {
  secrets.TOKEN = config.idr.secrets.api-token;
  template = "Authorization: Bearer $TOKEN";
};
```

Templates use `envsubst` to replace only the declared variables. Values are
inserted verbatim, so use a script when the output format needs escaping.
Inputs are text: a NUL byte in one is lost.
For example, this Nushell script creates a JSON file:

```nix
idr.secrets.app-config = {
  secrets.TOKEN = config.idr.secrets.api-token;
  exec = pkgs.writers.writeNu "app-config" ''
    {token: $env.TOKEN} | to json
  '';
};
```

`exec` runs through Bash; here it invokes the Nushell script, whose stdout becomes
the secret file. A generator can instead write to the path in `$out` (`$env.out`
in Nushell); that file takes precedence over stdout.

If the application reads secrets from environment variables, omit both
`template` and `exec` to generate a systemd `EnvironmentFile`:

```nix
idr.secrets.app-env.secrets.API_TOKEN = config.idr.secrets.api-token;
```

### Use a file of the machine

A source with only `path` is the file at that path. The machine does not
write it: an application keeps it, and it need not exist yet. A Nix path is
copied to the store, for a public file such as a CA certificate:

```nix
idr.secrets = {
  carrier-key.path = "/var/lib/carrier/tls/key.pem";
  carrier-ca.path = ./carrier-ca.pem;
};
```

Such a secret is named after its path, so every use of one file is one
secret. Outside the store, the machine gives the file the secret's group at
boot and at each deployment, and creates its missing directory, which the
group may write to. A secret that the machine generates from the file waits
until the file exists and its writer reloads the file's reload target, as
[Connect a service](#connect-a-service) describes.

`group` gives any secret an existing group instead of one of its own, such as
a group that another application reads the file with:

```nix
idr.secrets.site-cert = {
  path = "/var/lib/acme/example.com/cert.pem";
  group = "acme";
};
```

### Private groups

New secret groups and the reader and writer groups of
[OIDC tokens](../oidc-tokens/README.md) use the machine's
[private group range](../private-groups/README.md).

To free system GIDs on an existing machine, first check that persistent
files and ACLs do not depend on its runtime secret groups. Other groups
can receive the old numbers after migration. Enable this on the machine
and reboot when convenient.

```nix
{
  idr.migrateSecretGroupsOnBoot = true;
}
```

A running system keeps its assignments. The next boot gives new GIDs to the
groups in 400–999 of active SOPS secrets, generated secrets and OIDC tokens
with client credentials. Explicit GIDs, groups for files kept by
applications, device login groups and retired reservations stay in place.
The setting can remain enabled. Disabling it keeps the new assignments.

### Use a secret

`config.idr.secrets.<name>` is the declared secret:

| Field | Purpose |
|---|---|
| `path` | Runtime file path to pass to the application. |
| `group` | Group with read access to the file. |
| `reloadTarget` | Systemd target for propagating reloads. |
| `restartTarget` | Systemd target for propagating restarts. |

Files that the machine writes are owned by root with mode `0440` and the
secret's group.

### Secrets in module options

A module option that takes a secret accepts a declared one:

```nix
my-module.password = config.idr.secrets.my-password;
```

or a source written in its place, like an `idr.secrets` entry:

```nix
my-module.password = {
  sopsFile = ./password.enc.json;
  key = "password";
};
```

The inputs of a generated secret take both forms too, as in the
[template example](#generate-files-from-secrets).

A machine that provides a secret becomes a recipient of its SOPS file in the
generated `.sops.yaml`, even when the file is in another machine's or role's
directory of the same project; a file elsewhere needs a rule of its own in
`idr.sops.creation_rules`. List machines of other projects in the source's
`recipientMachines`. Recipients can decrypt the whole file, so keep a shared
secret in a file of its own; a machine's default SOPS file is refused.

### Take a secret in your own module

Give the option the type `top.idr-lib.types.secret`, read the secret's fields
from its value, and list the value in `idr.secrets-used`, so that the machine
provides a secret that was written in place:

```nix
# nix/my-module/nixos-module.nix
top: {config, lib, ...}: let
  cfg = config.my-module;
in {
  options.my-module.password = lib.mkOption {
    type = top.idr-lib.types.secret;
    description = "Password of the service.";
  };

  config = {
    idr.secrets-used = [cfg.password];
    systemd.services.my-module.serviceConfig.LoadCredential = "password:${cfg.password.path}";
  };
}
```

Then [connect the service](#connect-a-service). For a secret that a module
hands to another machine, pass `top.idr-lib.secretSourceOf secret` to an option
of type `top.idr-lib.types.secretSource` there: that machine provides it under
a name of its own. When your module only names a source for another machine
and its own machine does not read it, list the source's SOPS file in
`idr.secrets-recipients`, as `{file = source.sopsFile; inherit (source) recipientMachines;}`:
the machines of other projects that the source names become recipients of the
file then too.

### Modular services

A [modular service](https://nixos.org/manual/nixos/unstable/#modular-services)
declares its secrets in its own `idr.secrets` and reads them from its own
`idr.secrets`, as a machine does:

```nix
system.services.my-app = {config, ...}: {
  idr.secrets.api-token = {
    sopsFile = ./my-app.enc.json;
    key = "api_token";
  };
  systemd.service.serviceConfig.LoadCredential =
    "api-token:${config.idr.secrets.api-token.path}";
};
```

The machine provides each one as `svc-<service>--<name>`, here
`svc-my-app--api-token`. A nested service's name is joined with its parents' by
`-`, so `services.worker` of `my-app` provides `svc-my-app-worker--<name>`. All
units of a service share its secrets. A module the service imports can declare
an option of type `top.idr-lib.types.secret` and list its value in the service's
`idr.secrets-used`.

### Connect a service

For example, extend an existing `my-app` service to read the generated `app-env`
file and restart when its input secrets change:

```nix
systemd.services.my-app = let
  secret = config.idr.secrets.app-env;
in {
  wants = [secret.restartTarget];
  after = [secret.restartTarget];
  serviceConfig.EnvironmentFile = secret.path;
};
idr.secrets-restarts = [{service = "my-app"; target = config.idr.secrets.app-env.restartTarget;}];
```

An `EnvironmentFile` change requires a restart. A deployment that changes the
secret restarts the service itself, as for a change of its unit: it waits for
the restart and fails when it fails. A deployment does not know of a change
to a file that the machine does not make, as one that an application keeps:
whoever writes the file restarts the services listed with its restart target
in `idr.secrets-restarts` and reloads its reload target, as the renewal of a
certificate by ACME does here:

```nix
idr.secrets.site-key = {
  path = "/var/lib/acme/example.com/key.pem";
  group = "acme";
};
idr.secrets-restarts = [{service = "my-app"; target = config.idr.secrets.site-key.restartTarget;}];
security.acme.certs."example.com" = {
  postRun = "systemctl --no-block try-restart my-app.service";
  reloadServices = [config.idr.secrets.site-key.reloadTarget];
};
```

The reload also generates anew the secrets made from the file, as an
`app-env` with the key among its `secrets`, and the machine then restarts the
services listed for them.

If the application reads the file itself, give it read access by adding
`secret.group` to its `serviceConfig.SupplementaryGroups`. If it can reread the
file on reload, leave it out of `idr.secrets-restarts` and follow the
secret's reload target:

```nix
systemd.services.my-app = let
  secret = config.idr.secrets.app-env;
in {
  wants = [secret.reloadTarget];
  after = [secret.reloadTarget];
  partOf = [secret.reloadTarget];
  unitConfig.ReloadPropagatedFrom = [secret.reloadTarget];
};
```

A changed template or generator reloads or restarts the service too, when it
changes the generated file.

A reload that a target propagates cannot fail a deployment. For a modular
service whose refused reload must fail it, list the reload targets in the
service's `idr.secrets-reloads`: the deployment then reloads the service
itself and waits for it.

A modular service lists the restart targets in its own `idr.secrets-restarts`,
and those that its other units restart for in `idr.secrets-restarts-units`,
by the units' names. Its instances can
[restart by turns](../mesh/README.md#health-checks-and-rolling-restarts):

```nix
system.services.my-app = {config, ...}: {
  idr.secrets.token = {sopsFile = ./my-app.enc.json; key = "token";};
  idr.secrets-restarts = [config.idr.secrets.token.restartTarget];
  systemd.service.serviceConfig.LoadCredential = "token:${config.idr.secrets.token.path}";
};
```

For both lists, a secret of a JSON SOPS file has changed when its encrypted
value in the file has. SOPS keeps that value while other values or the
recipients of the file change, and renews it with the file's data key: the
deployment after a [key rotation](../../docs/key-rotation.md) reloads and
restarts these services too. With another format, any change of the file
counts.
