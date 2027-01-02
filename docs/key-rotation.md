## Key rotation

### Generated secrets

Declare [`generate`](../nix/secrets/README.md#generate-a-sops-value) on
the owning secret. Use the development shell of that project. A credential
shared across machines rotates once, even when every replica declares it.

| Command | Selection |
| --- | --- |
| `idr-rotate-keys --generated` | Due and missing generated credentials across the project, including scripts and certificates |
| `idr-rotate-keys --generated web-1` | Generators declared on `web-1`, including any shared by other machines |
| `idr-rotate-keys --only 'nix/role/web/reader.enc.json#password'` | A credential by project-relative file and field |
| `idr-rotate-keys --initialize` | Missing local credentials, including requested next values |
| [`idr-update-certs`](../nix/idr/certs/README.md#issue-and-update) | Certificates and authorities |

A rotation, also of [machine keys](#machine-keys), replaces the
[lab values](lab-vms.md#rotate-lab-values) of what it replaces. Commit them
together.

Supply provider credentials for the selected [scripts](../nix/secrets/README.md#run-a-generator-in-ci)
and certificate issuers. Review and commit the encrypted changes, then
deploy **all** machines that use those values, including machines in other
projects after updating their inputs. Projects sharing generated sources
need an IDR version that understands generated secrets. When the verifier
is in another project, declare the required `nextOf` and `previousOf`
outputs in the owning project. Set `retainFor` there to cover every reader. Only the owning project can prepare
it. Pin credentials there with `rotate = null` when a remote service
requires a coordinated migration. For an external
provider, verify the replacement on all consumers before retiring the
old credential.

Plan for a worst-case gap of 24 hours between the first and last
deployments in either order. A verifier updated first must keep accepting
the old key until the last issuer switches and its last tokens expire.
For tokens valid for one hour, allow at least 25 hours plus the time
between promotion and deployment, reload and drain delays and clock margin. Use the service's rotation procedure. Modules
outside IDR must arrange their own handover.

For [`nextOf`](../nix/secrets/README.md#prepare-the-next-value), verify that
consumers have the prepared value before promoting it. The issuer publishes
the [previous value](../nix/secrets/README.md#keep-the-previous-value-during-rotation)
for generated credentials when requested. Even a new verifier can accept
old clients during that interval.
For a [private CA](../nix/idr/certs/README.md#rotate-a-private-authority),
use `trustBundleOf` to give new machines the same trust as existing ones.
Selecting a CA with `--only` also reissues certificates affected by its
replacement. Deploy the new chains, keys and trust bundles together.
Complete a rotation before starting another.

When you supply a rotating `generate.password` or `generate.random` secret
to one of these modules, it arranges the overlap.

- [LDAP](../nix/ldap/README.md#applications) reader accounts and
  [Valkey](../nix/valkey/README.md#users-and-passwords) users, clients
  and members accept the prepared value alongside the current one
  and retain the previous one for 48 hours.
- [RabbitMQ](../nix/rabbitmq/README.md#declarations) cluster members keep
  the previous Erlang cookie for 48 hours and coordinate the change.
- [MongoDB](../nix/mongodb/README.md) members share a prepared key
  during rolling restarts. [Coturn](../nix/coturn/README.md) and
  [GlitchTip](../nix/glitchtip/README.md) add the lifetime of issued
  credentials to the rollout window.
- [imgproxy](../nix/imgproxy/README.md#rotate-signing-pairs) uses one
  hex-encoded `generate.random` secret of 64 bytes for a signing key
  and salt. It retains the previous pair for the URL lifetime plus 48 hours.

[MongoDB](../nix/mongodb/README.md), [RabbitMQ](../nix/rabbitmq/README.md)
and [RustFS](../nix/rustfs/README.md) clients can opt into `rotation` with
three reserved login names and a single generated password. Install the
first two names before promoting the successor. Then each routine rotation
takes one deployment in either order.

| Stage | Client login | Accepted logins |
| --- | --- | --- |
| Initial deployment | A | A, B |
| First promotion | B | A, B, C |
| Previous login expires | B | B, C |
| Second promotion | C | B, C, A with fresh credentials |

Use the imported client's credential settings so it can follow both
the name and password. Restart on a change or select `onChange = "reload"`
for a client that rereads the credential file. Use fixed logins when an
external system depends on the name. [Dex](../nix/dex/README.md#rotate-secrets)
rotates its clients' IDs and secrets in the same way. When rolling application code back
after expiry, keep the current credentials.

For [Authelia storage](../nix/authelia/README.md#state-and-backups),
use `rotate = null` and re-encrypt the database as part of a key change.
A routine sweep reports each blocked key and continues with the others.
A blocked certificate key can still renew its certificate. A forced
replacement of a blocked key fails.

Use `--force` with a generated selection to replace both current and
prepared values. `rotate = null` disables key replacement even then.
For passwords, random values, key pairs, preshared keys, script outputs
and certificate keys, each updated machine resets the corresponding `previousOf`
history. Machines still running the old configuration keep their old trust.
Re-encrypting the SOPS file can reload or restart readers of other
fields in the same file.

If a private key leaked, remove any compromised SOPS recipients, rotate
the affected SOPS data keys and issue fresh credentials. Stop trusting
the old keys on each verifier. An immediate cutoff can interrupt service.

### Machine keys

`idr-rotate-keys` regenerates expired SSH host keys (normal and initrd) and the root
password in the machine's `secrets.enc.json`, and the disk key in `disk-key.enc.json`.
On machines advertising [LAN discovery](../nix/connectivity/lan/README.md)
it also rotates the signing key. Deploy the machines that trust it within
the configured overlap.
Run it from a development shell that can decrypt the machine's secrets and any
affected role secrets after rotation.

Use the deploy-rs node name to rotate, copy, and [deploy](deployment.md).
If `idr-rotate-keys` rotates the normal SSH host key, follow the steps for
[roles from another repository](mk-role.md#roles-from-another-repository)
before deploying.

```sh
idr-rotate-keys some-machine
idr-copy-extra-files some-machine
deploy -s .#some-machine -- -L
```

Rotating the normal SSH host key also updates its SOPS recipient and rotates the
data keys in this repository's affected files. Application credentials such as API
tokens keep their values during this operation. The deployment still
reloads or restarts the services that follow a secret of those files through
[`idr.secrets-reloads` or `idr.secrets-restarts`](../nix/secrets/README.md#connect-a-service).

Use `idr-rotate-keys some-machine --force` to rotate all machine keys immediately.

If you use an [unlock server](../nix/disk-unlock/README.md), update its input for
the machine's repository and redeploy the unlock server to load the rotated keys.

### Rotation intervals

A key is due when its interval has elapsed since `modified_ts` (Unix seconds).
IDR records this alongside the secret.

```json
{
  "disk_key@_unencrypted": "interval=90day modified_ts=1780973191"
}
```

For a generated secret, set `rotate.interval` on the owning declaration
to override the annotation. To change an annotation directly, edit it
through SOPS and preserve the existing `modified_ts`.

```sh
sops nix/machine/some-machine/disk-key.enc.json
```

The default interval for new annotations is `90day`. Set
`IDR_ROTATION_DEFAULT_INTERVAL` to change that default. Existing annotations keep
their intervals. The date tells the command when to rotate a credential.
A manually supplied credential needs its own replacement procedure.

### Revoke old disk keys

Activation reads the disk key through SOPS and adds it to the managed LUKS2
devices: Disko devices with `initrdUnlock = true` whose `passwordFile` uses IDR's
configured disk-key path. Previous keys remain usable until you revoke them.
A disk key that is a whole SOPS file, declared without `key`, installs the
machine, but IDR neither rotates it nor unlocks with it.
After deploying and verifying the new system, run:

```sh
idr-revoke-old-disk-keys some-machine
```

The command uses the running generation's disk key and verifies it on every
managed disk before removing any slots. It accepts `--host`, `--user`, and
`--port` overrides.

IDR marks its keyslots in the LUKS2 header and removes only older marked slots.
Unmarked slots, including manually added keys, are preserved.

### Rollback and recovery

SSH host keys use versioned persistent paths, so copying new keys preserves the
ones required by older generations.

Keep the encrypted recovery bundle (`/persist/var/lib/idr/disk-key-recovery/current`
in the default layout) and the retained SSH host keys.
They let older generations recover the valid disk key and add their own after
revocation.

Recovery runs after the disks are mounted. To boot an older generation, unlock
it using the currently valid disk key. `idr-unlock-disks` reads the key from the
current repository configuration; for a historical initrd SSH key, follow
[unlocking with an older host key](unlock-disks.md#older-initrd-host-keys).
