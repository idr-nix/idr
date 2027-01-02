## Runtime secrets

Declare a secret once in the role or machine that owns it. IDR can
[generate a persistent value](#generate-a-sops-value) in the project checkout
or read a value you already have. At deployment
[sops-nix](https://github.com/Mic92/sops-nix) provides the secret as a file.
On the machine, `template` and `exec` can
[derive more files](#generate-files-from-secrets) from these inputs.

Unless they say otherwise, the examples below belong in a role's NixOS
module, with `config`, `pkgs` and the role's
[`meta`](../../docs/mk-role.md#role-metadata) available. A secret that a
machine declares for itself needs no ID in its name.

### Read a SOPS secret

First, create an encrypted file and grant access as described in
[role secrets](../../docs/mk-role.md).

For example, to read `api_token` from an adjacent `secrets.enc.json`:

```nix
idr.secrets."api-token-${meta.id}" = {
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

### Generate a SOPS value

Set `generate` on the secret that owns the SOPS field. This machine module
declares a password, a storage key, a signing identity and a token that you
write yourself.

```nix
top: {config, ...}: let
  s = config.idr.secrets;
in {
  idr.secrets = {
    reader = {
      sopsFile = ./reader.enc.json;
      key = "password";
      generate.password.length = 64;
      rotate.interval = "60day";
    };
    installationKey = {
      sopsFile = ./storage.enc.json;
      key = "storage";
      generate.random = {
        bytes = 32;
        encoding = "hex";
      };
      rotate = null;
    };
    signer = {
      sopsFile = ./signing.enc.json;
      key = "signer";
      generate.ssh.type = "ed25519";
    };
    signerPublic.publicKeyOf = s.signer;
    nextSignerPublic.nextOf = s.signerPublic;
    providerToken = {
      sopsFile = ./provider.enc.json;
      key = "token";
      lab.generate.random = {};
    };
  };
}
```

Use `generate.password.length` for alphanumeric characters or
`generate.random` for a byte count encoded as `hex` or `base64`.
`generate.ssh.type` accepts `ed25519`, `ecdsa` or `rsa`. Use
`generate.wireguard = {};` for a WireGuard pair or
`generate.wireguard.psk = true;` for a preshared key. Use a JSON SOPS
file for public key metadata. A generated SSH or WireGuard pair exposes
its public string at `config.idr.secrets.<name>.publicKey` for Nix options
such as the public key of a WireGuard peer. For a Nix cache use
[`generate.nixSigningKey.name`](../niks3/README.md). Its `publicKeys`
list includes the prepared key and earlier keys needed to verify cached
paths. Passwords and random values can also share a YAML file.

The development shell initializes missing local values unless `CI` is set.
In CI, run `idr-rotate-keys --initialize` in the job that prepares the
encrypted files. Commit them before deploying from other checkouts. By default
[`idr-rotate-keys --generated`](../../docs/key-rotation.md#generated-secrets)
replaces each value when due. Set `rotate = null` to generate a value once
and keep it, for example when changing it requires a data migration.

A [lab VM](../../docs/lab-vms.md#lab-values) reads a lab value in place of
each, without access to the project's secrets. It is generated as `generate`
says, or as `lab.generate` says, as for the token above.

You can also declare a generated value in a [modular service](#modular-services)
or, for a shared declaration, in a role's `flake-module.nix`. Read the
latter as `top.config.idr.secrets.<name>` in the role. Give replicas the
same SOPS file and field to share one credential and rotation schedule.
Use [`generate.acme`](../idr/certs/README.md) for ACME or
[`generate.ca` and `generate.certificate`](../idr/certs/README.md#certificate-authorities)
for private authorities and TLS certificates. Select the presentation
chain with `chainOf` or the chain and key together with `combinedPemOf`.
`certificateOf` gives the current certificate for a private CA or a
certificate it issues. For ACME it gives the issued chain.

### Prepare the next value

In the example, `signerPublic` and `nextSignerPublic` give verifiers the
two public keys as files. In SOPS the private keys are `signer` and
`signer_next`. The public keys are `signer_pub_unencrypted` and
`signer_next_pub_unencrypted`. Share the public references through role
attributes. Only the signer's machines and authorized operators should be
recipients of the file holding the private keys.

`nextOf` prepares one replacement in advance. Every reference to it gives
the same value. To prepare another password, set
`idr.secrets.nextReader.nextOf = config.idr.secrets.reader;` on the owner.
On routine rotation IDR promotes the exact prepared value and generates
its successor. Prepare only credentials that can coexist. For a signing
service, have each verifier trust the current and next keys and retain
the previous one for the [overlap](../../docs/key-rotation.md#generated-secrets).
When adding `nextOf`, deploy the new trust material before the first
promotion.

### Run a generator in CI

Use `generate.script` for a provider or a local generator of your own.
The script is Bash text and can run any program available to the job.
Here `vendor-cli` stands for a provider tool that reads `VENDOR_API_TOKEN`
from the environment and can issue a second token while the first works.

```nix
# nix/role/web/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
idr.secrets = {
  "vendorToken-${meta.id}" = {
    sopsFile = ./vendor.enc.json;
    key = "token";
    generate.public = true;
    generate.script = ''
      : "''${VENDOR_API_TOKEN:?VENDOR_API_TOKEN is required}"
      vendor-cli issue --request-id "$IDR_REQUEST_ID" --id-out "$publicOut" > "$out"
    '';
  };
  "vendorId-${meta.id}".publicKeyOf = config.idr.secrets."vendorToken-${meta.id}";
  "nextToken-${meta.id}".nextOf = config.idr.secrets."vendorToken-${meta.id}";
};
```

Run the [rotation command](../../docs/key-rotation.md#generated-secrets)
in a trusted checkout with only the credentials needed for that job.
For this example, run
`idr-rotate-keys --only 'nix/role/web/vendor.enc.json#token'`.
The script runs at the project root. It inherits the runner's environment
with `SOPS_*`, `IDR_*` and SSH agent settings removed before IDR supplies
the request variables. The development shell's startup, deployment and
boot never invoke the script.

Script text enters the Nix store. Keep credentials in the CI environment
and out of Nix expressions, command arguments and logs. Write one
nonempty UTF-8 value to the protected file `$out`. Return a nonzero
status on failure.

For a provider with a public identifier, set `generate.public = true` and
write the identifier alone to `$publicOut`. In the example the public
field is `token_pub_unencrypted`. Use the `publicKey` of the token in Nix or
`vendorId-<role-id>` as a runtime file. IDR promotes the identifier together
with the secret. Omit the setting and `$publicOut` for a secret alone.

The generator receives `IDR_SLOT` (`current` or `next`) and `IDR_REQUEST_ID`.
Retry with the same command and unchanged input. Have the provider recover
the same result for that request ID. Use a new SOPS key when provisioning
a separate credential. Deleting a field and its history can repeat the
initial request ID.

With `nextOf` the first run issues two credentials. Routine
rotation calls the script once for the new `next`. The provider must
allow the old, current and prepared credentials to coexist until the
last client has switched. Retire old credentials at the provider after
verifying the new one with the running application.

### Keep the previous value during rotation

For a service that accepts two passwords, give it the current password
and a second secret with `previousOf`. This modular service reads two
systemd credentials.

```nix
# nix/role/gateway/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
system.services."gateway-${meta.id}" = {config, ...}: let
  inherit (config.idr.secrets) password previous;
in {
  idr.secrets = {
    password = {sopsFile = ./gateway.enc.json; key = "password"; generate.password = {};};
    previous = {
      previousOf = password;
      retainFor = 172800;
    };
  };
  idr.secrets-restarts = [password.restartTarget previous.restartTarget];
  systemd.service.serviceConfig.LoadCredential = [
    "password:${password.path}"
    "previous:${previous.path}"
  ];
};
```

Both files initially contain the current credential. During rotation the
second file contains the value that was just replaced. After `retainFor`
seconds it returns to the current value and triggers its reload or restart
targets, even without another deployment.

For generated passwords, random values, SSH, WireGuard and Nix signing
keys and script outputs, declare `previousOf` in the owning project.
IDR publishes the predecessor in the same SOPS file, encrypted for private
outputs. A request for only the previous public key retains only public
material. The clock starts at promotion in the checkout. A newly provisioned
machine sees the same predecessor and deadline as an existing one.
Reboots and deployments do not restart the clock. To cover the full
24-hour rollout, include the delay before deployment and any credential
lifetime in the interval. The default is one day.

The issuer keeps the longest requested interval. Each reader uses its own
interval up to that limit. Routine rotation waits until the overlap ends.
The next maintenance run can replace the expired field in SOPS. Expiry
changes what the service reads, without erasing earlier Git revisions.

Use [`trustBundleOf`](../idr/certs/README.md#rotate-a-private-authority)
for certificates. For manual secrets, derived files and sources without
published history, each machine remembers the last value it installed.
That local history is private state under `/var/lib/nixos/idr-secret-history`.
A fresh machine has no such state. Protect this directory and its backups.

With [telemetry](../telemetry/README.md), the `idr-secrets` source reports
how many files each phase handles and its elapsed and CPU time. The
`idr-secret-history` LogQL rules flag repeated failures and phases over
10 seconds or one CPU second, excluding the wait for expiry.

### Generate files from secrets

To generate a file, list its input secrets under `secrets`. They can
be read from SOPS or generated themselves.

For example, expose the API token as `TOKEN` and use it in a template:

```nix
idr.secrets."auth-header-${meta.id}" = {
  secrets.TOKEN = config.idr.secrets."api-token-${meta.id}";
  template = "Authorization: Bearer $TOKEN";
};
```

Templates use `envsubst` to replace only the declared variables. Values are
inserted verbatim, so use a script when the output format needs escaping.
Inputs are text: a NUL byte in one is lost.
For example, this Nushell script creates a JSON file:

```nix
idr.secrets."app-config-${meta.id}" = {
  secrets.TOKEN = config.idr.secrets."api-token-${meta.id}";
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
idr.secrets."app-env-${meta.id}".secrets.API_TOKEN = config.idr.secrets."api-token-${meta.id}";
```

### Use a file of the machine

A source with only `path` is the file at that path. The machine does not
write it: an application keeps it, and it need not exist yet. A Nix path is
copied to the store, for a public file such as a CA certificate:

```nix
idr.secrets = {
  "carrier-key-${meta.id}".path = "/var/lib/carrier-${meta.id}/tls/key.pem";
  "carrier-ca-${meta.id}".path = ./carrier-ca.pem;
};
```

Such a secret is named after its path, so every use of one file is one
secret. Outside the store, the machine gives the file the secret's group at
boot and at each deployment, and creates its missing directory, which the
group may write to. A secret that the machine generates from the file waits
until the file exists and its writer reloads the file's reload target, as
[Connect a service](#connect-a-service) describes. At boot it is generated
after the local filesystems are mounted, so a local filesystem that itself
needs a generated secret, such as its key, takes the mount option `nofail`.
A file on a filesystem that mounts later is not waited for.

`group` gives any secret an existing group instead of one of its own, such as
a group that another application reads the file with:

```nix
idr.secrets."site-cert-${meta.id}" = {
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
my-module.password = config.idr.secrets."my-password-${meta.id}";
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

Keep every SOPS file in the directory of a machine or of a role. A machine
that provides a secret becomes a recipient of its SOPS file in the generated
`.sops.yaml`, even when the file is in another machine's or role's directory
of the same project. List machines of other projects in the source's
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

Then [connect the service](#connect-a-service).

A secret of another machine works in the same option and keeps the name that
it has there, which this machine must not give to another secret. When your
module knows that a secret belongs to another machine, give the option the
type `top.idr-lib.types.sharedSecret` instead: the secret then gets a name of
its own on this machine.

For a secret that only another machine reads, use
`top.idr-lib.types.secretSource`, which takes the same values and gives the
secret's source. Elsewhere, get the source with
`top.idr-lib.secretSourceOf secret`. When your module only names a source for
another machine and its own machine does not read it, list the source's SOPS
file in `idr.secrets-recipients`, as
`{file = source.sopsFile; inherit (source) recipientMachines;}`: the machines
of other projects that the source names become recipients of the file then too.

### Modular services

A [modular service](https://nixos.org/manual/nixos/unstable/#modular-services)
declares its secrets in its own `idr.secrets` and reads them from its own
`idr.secrets`, as a machine does:

```nix
# nix/role/my-app/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
system.services."my-app-${meta.id}" = {config, ...}: {
  idr.secrets.api-token = {
    sopsFile = ./my-app.enc.json;
    key = "api_token";
  };
  systemd.service.serviceConfig.LoadCredential =
    "api-token:${config.idr.secrets.api-token.path}";
};
```

The machine provides each one as `svc-<service>--<name>`, here
`svc-my-app-<role-id>--api-token`. A nested service's name is joined with its
parents' by `-`, so `services.worker` of `my-app` provides
`svc-my-app-<role-id>-worker--<name>`. All units of a service share its
secrets. A module the service imports can declare an option of type
`top.idr-lib.types.secret` and list its value in the service's
`idr.secrets-used`.

### Connect a service

For example, this service reads the generated environment file and restarts
when its input secrets change:

```nix
systemd.services."my-app-${meta.id}" = let
  secret = config.idr.secrets."app-env-${meta.id}";
in {
  # ... process and other settings
  wants = [secret.restartTarget];
  after = [secret.restartTarget];
  serviceConfig.EnvironmentFile = secret.path;
};
idr.secrets-restarts = [{service = "my-app-${meta.id}"; target = config.idr.secrets."app-env-${meta.id}".restartTarget;}];
```

An `EnvironmentFile` change requires a restart. A deployment that changes the
secret restarts the service itself, as for a change of its unit: it waits for
the restart and fails when it fails. A deployment does not know of a change
to a file that the machine does not make, as one that an application keeps:
whoever writes the file restarts the services listed with its restart target
in `idr.secrets-restarts` and reloads its reload target, as the renewal of a
certificate by ACME does here:

```nix
idr.secrets."site-key-${meta.id}" = {
  path = "/var/lib/acme/example.com/key.pem";
  group = "acme";
};
idr.secrets-restarts = [{service = "my-app-${meta.id}"; target = config.idr.secrets."site-key-${meta.id}".restartTarget;}];
security.acme.certs."example.com" = {
  postRun = "systemctl --no-block try-restart my-app-${meta.id}.service";
  reloadServices = [config.idr.secrets."site-key-${meta.id}".reloadTarget];
};
```

The reload also generates anew the secrets made from the file, as an
environment file with the key among its `secrets`, and the machine then
restarts the services listed for them.

If the application reads the file itself, give it read access by adding
`secret.group` to its `serviceConfig.SupplementaryGroups`. If it can reread the
file on reload, leave it out of `idr.secrets-restarts` and follow the
secret's reload target:

```nix
systemd.services."my-app-${meta.id}" = let
  secret = config.idr.secrets."app-env-${meta.id}";
in {
  # ... process and other settings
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
# nix/role/my-app/nixos-module.nix, in the my-app service
idr.secrets-restarts = [config.idr.secrets.api-token.restartTarget];
```

For both lists, a secret of a JSON SOPS file has changed when its encrypted
value in the file has. SOPS keeps that value while other values or the
recipients of the file change, and renews it with the file's data key: the
deployment after a [key rotation](../../docs/key-rotation.md) reloads and
restarts these services too. With another format, any change of the file
counts.
