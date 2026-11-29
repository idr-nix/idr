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
idr.secrets-source.api-token = {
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

### Generate files from secrets

To generate a file, list its input secrets under `secrets`. These references can
point to SOPS sources or other generated files.

For example, expose `api-token` as `TOKEN` and use it in a template:

```nix
idr.secrets-source.auth-header = {
  secrets.TOKEN = config.idr.secrets.api-token;
  template = "Authorization: Bearer $TOKEN";
};
```

Templates use `envsubst` to replace only the declared variables. Values are
inserted verbatim, so use a script when the output format needs escaping.
Inputs are text: a NUL byte in one is lost.
For example, this Nushell script creates a JSON file:

```nix
idr.secrets-source.app-config = {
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
idr.secrets-source.app-env.secrets.API_TOKEN = config.idr.secrets.api-token;
```

### References and permissions

Use `top.idr-lib.types.secret` for module options that accept secret references.

Use `config.idr.secrets.<name>` to access a declared secret:

| Field | Purpose |
|---|---|
| `path` | Runtime file path to pass to the application. |
| `group` | Group with read access to the file. |
| `reloadTarget` | Systemd target for propagating reloads. |
| `restartTarget` | Systemd target for propagating restarts. |

Files are owned by root with mode `0440` and a group for each secret.

When a module option accepts an IDR secret reference, such as the certificate
options in [LDAP](../ldap/README.md), pass the whole reference.

### Secret references or sources

Options of type `top.idr-lib.types.secretOrSource` accept either a reference:

```nix
my-module.password = config.idr.secrets.my-password;
```

or a source, written like an `idr.secrets-source` entry:

```nix
my-module.password = {
  sopsFile = ./password.enc.json;
  key = "password";
};
```

For a generated `secretSource`, declare each input in `secrets` as another
source. This lets every machine that uses the generator find its SOPS files,
including inputs of nested generators. Options of type `secretOrSource` also
accept a runtime reference at the top level. Local generators declared in
`idr.secrets-source` can use `config.idr.secrets.<name>` as an input, as in the
[template example](#generate-files-from-secrets).

Recipients change only when you pass a source, never a reference. The machine
that uses the source becomes a recipient of its SOPS file in the generated
`.sops.yaml`, even when the file is in another machine's or role's directory of
the same project; a file elsewhere needs a rule of its own in
`idr.sops.creation_rules`. List machines of other projects in the source's
`recipientMachines`. Recipients can decrypt the whole file, so keep a shared
secret in a file of its own; a machine's default SOPS file is refused.

Nothing resolves such an option for you. In your own module, register its value
in `idr.secrets-source` under a name you choose and read
`config.idr.secrets.<that name>`:

```nix
options.my-module.password = lib.mkOption {
  type = top.idr-lib.types.secretOrSource;
};

config = {
  idr.secrets-source.my-module-password = config.my-module.password;
  systemd.services.my-module.serviceConfig.LoadCredential =
    "password:${config.idr.secrets.my-module-password.path}";
};
```

This works for both forms. A reference creates no new secret: the name just
points to the existing one. Then [connect the service](#connect-a-service).

### Modular services

A [modular service](https://nixos.org/manual/nixos/unstable/#modular-services)
declares its secrets in its own `idr.secrets-source` and reads them from its own
`idr.secrets`, with the same references and sources as above:

```nix
system.services.my-app = {config, ...}: {
  idr.secrets-source.api-token = {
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
an option of type `top.idr-lib.types.secretOrSource` and set
`idr.secrets-source.<name>` from it.

### Connect a service

For example, extend an existing `my-app` service to read the generated `app-env`
file and restart when its input secrets change:

```nix
systemd.services.my-app = let
  secret = config.idr.secrets.app-env;
in {
  wants = [secret.restartTarget];
  after = [secret.restartTarget];
  partOf = [secret.restartTarget];
  serviceConfig.EnvironmentFile = secret.path;
};
```

An `EnvironmentFile` change requires a restart.

If the application reads the file itself, give it read access by adding
`secret.group` to its `serviceConfig.SupplementaryGroups`. If it can reread the
file on reload, replace `restartTarget` with `reloadTarget` in the example and
add this to the service definition:

```nix
unitConfig.ReloadPropagatedFrom = [secret.reloadTarget];
```

A changed template or generator reloads or restarts the service too, when it
changes the generated file.
