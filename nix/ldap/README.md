## LDAP

Run OpenLDAP on the [service mesh](../mesh/README.md) or locally. The directory
publishes team members and groups. Each application has its own reader
account. Users can change their own password when given an initial
password. All other changes come from the team input or role by deployment.

### A directory

The role declares the mesh ID of the directory in its
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/directory/flake-module.nix
idr.meta.roles.directory.directoryId = "bbbbbbbbbbbb";
```

```nix
# nix/role/directory/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.directory;
  cfg = config.idr.roles.${meta.name};
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the team directory";

  config = lib.mkIf cfg.enable {
    system.services."directory-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.ldap];
      idr.mesh.id = meta.directoryId;
      idr.ldap = {
        domain = "example.com";
        clients.authelia = {
          meshId = top.self.idr.meta.roles.auth.authId;
          psk = {sopsFile = ./auth.enc.json; key = "psk"; generate.wireguard.psk = true;};
          passwords = [{sopsFile = ./auth.enc.json; key = "bind"; generate.password = {};}];
        };
      };
    };
  };
}
```

Enable the role on each directory machine. The example listens on port
389 inside the workload namespace. Set `idr.ldap.port` to change it.
Only Authelia's mesh service can reach the port. WireGuard encrypts the
connection. For remote clients outside the mesh use an
[Envoy ingress](../envoy/README.md#gateways) with TLS.

Keep each application's preshared key and bind password in a separate
[SOPS file](../secrets/README.md#generate-a-sops-value). IDR generates
both once for all replicas. The directory and application machines can
decrypt that application's file.

### Users and groups

Each [team member](../../docs/team-input.md) without `system = true` needs
`firstName`, `lastName` and `mail`. By default the member name becomes the
LDAP `uid`. Override fields or add users in the role. Use `lib.mkForce` on
`users` to replace the complete set.

```nix
# In the directory service
idr.ldap.users = {
  John = {
    mail = "john@example.com";
    initialPasswordHash = "{ARGON2}$argon2id$v=19$m=65536,t=2,p=1$wvYVBW6Svr7GwpwF1mz7Ig$figcLNMi1umqcHhUw9nbmKEYhH7JyXfID2vWGWLINhg";
  };
  guest = {
    firstName = "Guest";
    lastName = "Reader";
    mail = "guest@example.com";
    groups = ["visitors"];
    passwordHashes = [{sopsFile = ./users.enc.json; key = "guest";}];
  };
};
```

John binds as `uid=John,ou=users,dc=example,dc=com` and can read his own
entry. Each group has a `groupOfUniqueNames` entry under `ou=groups`,
with a `uniqueMember` for each user. The user's `memberOf` lists the group
DNs. Users can publish `sshPublicKey` and `agePublicKey`. For a POSIX account
give a [uidNumber](../../docs/mk-module.md#uidgid-selection) and optionally
a different `gidNumber`.

### Passwords

Give each user one of the following in `idr.ldap.users`.

- `initialPasswordHash` is a literal hash of a temporary password and
  enters the Nix store. Use a strong, unique temporary password. The user must change it
  before signing in. A new hash resets the password and requires another
  change. Redeploying the same hash preserves the user's choice. The role
  can override the [team input](../../docs/team-input.md) as for John above.
- A nonempty `passwordHashes` list takes precedence. Each
  [runtime secret](../secrets/README.md) file holds one hash. Any listed password
  works and the user cannot change it. To rotate, add the new hash and
  deploy, switch passwords, then remove the old hash and deploy again.
- With neither, the entry remains searchable without password login.

For initial passwords configure a [password volume](#replicas) and
[Authelia's password change flow](../authelia/README.md#ldap). Only the
user can change a password over LDAP. No reader or administrator can reset
it. OpenLDAP accepts a temporary password for a restricted bind. A client
that checks only whether the bind succeeded can mistakenly grant access.
Use only clients that enforce the change for these users, or
[exclude them](../dex/README.md#directory-accounts) in the client's search.

A user can also delete the own password. The entry then stays searchable
without a login, and redeploying the same hash does not bring one back:
deploy a new `initialPasswordHash` to every candidate. The directory knows
only the last hash it was given, so returning to an earlier one, as a
rollback does, makes that temporary password valid again. Changing
`idr.ldap.domain` returns every user to the initial password and discards
the chosen ones. Renaming a user, or removing and adding one again, does the
same for that user.

A secret that holds no valid password costs only the login through it. The
deployment succeeds and the directory serves. The alert
`IdrLdapPasswordsUnusable` fires until you deploy a corrected secret, and
the unit's journal names the account.

Prefer [Argon2id](https://cheatsheetseries.owasp.org/cheatsheets/Password_Storage_Cheat_Sheet.html#argon2id).
The following command prompts for a password and generates a salted
`{ARGON2}` hash. Check the output for `$argon2id$`. With the bundled
OpenLDAP, `m=65536,t=2,p=1` uses 64 MiB and two passes per guess.

```sh
nix shell nixpkgs#openldap -c slappasswd -o module-load=argon2 -h '{ARGON2}'
```

For a [yescrypt](https://manpages.debian.org/unstable/libcrypt-dev/crypt.5.en.html#yescrypt)
hash, use the following command. Copy its entire `$y$` value. LDAP accepts
existing `{CRYPT}` hashes of yescrypt, scrypt, bcrypt and SHA-512 crypt
(`{CRYPT}$6$...`), and adds `{CRYPT}` to bare crypt hashes. It cannot
verify MD5 or SHA-256 crypt (`$1$`, `$5$`).

```sh
nix shell nixpkgs#mkpasswd -c mkpasswd --method=yescrypt --rounds=7
```

Both algorithms make each guess cost memory and CPU time. Choose the
highest cost that keeps login latency and memory use acceptable at peak
load.

### Applications

In the application's role, import `idr.ldap.clients.<name>.module` from
the directory service on any replica. See the [Authelia example](../authelia/README.md#ldap).

The module configures any mesh peering, marks the directory as a
[mesh dependency](../mesh/README.md#health-checks-and-rolling-restarts) of the
application by default, and exposes the following fields under
`config.idr.ldap-client.<name>` in the application.

| Field | Value |
|---|---|
| `host`, `port`, `address` | Mesh DNS name or `localhost`, port and complete LDAP URL |
| `baseDN` | Search base, here `dc=example,dc=com` |
| `bindDN` | Reader DN, here `cn=authelia,ou=services,dc=example,dc=com` |
| `passwordChanges` | Whether the client must enforce an initial password change |
| `password` | First entry of `passwords` as a local runtime secret |

The application's main unit can read `password.path` and restarts when it
changes. The reader can read the directory except for password hashes.
Anonymous binds are disabled.

For a rotating `generate.password` or `generate.random` reader secret,
LDAP handles the [overlap](../../docs/key-rotation.md#generated-secrets).
Deploy all readers and directory machines together.

For a manually supplied password, append the new secret to `passwords`
and deploy. Move it to the front and deploy, then remove the old one and
deploy. Complete each deployment across all machines before starting
the next.

### Replicas

For fixed passwords only, run the same role on several machines. Each
instance builds a read-only directory at startup. Mesh DNS selects ready
replicas and deployments restart them in turn. No directory state needs a
backup. A revocation takes full effect for new binds after all replicas
have updated. Applications can retain existing sessions.

For user-managed passwords, the directory runs as a
[mesh singleton](../mesh/README.md#a-single-active-instance) on a Ceph RBD
image with exclusive locking. Declare the image and a
[Ceph client](../ceph/README.md#clients) for storage, whose mesh ID differs
from the directory's. Configure all candidates with the same IDs, image
and service UID, then extend the role above.

```nix
# nix/role/directory/flake-module.nix
idr.meta.roles.directory.storageId = "cccccccccccc";
```

```nix
# In the directory role's config = lib.mkIf cfg.enable { ... }
users.groups."directory-${meta.id}".gid = 15100;
users.users."directory-${meta.id}" = {
  isSystemUser = true;
  group = "directory-${meta.id}";
  uid = 15100;
};

# In the directory service
idr.ldap.passwordVolume = {user = "directory-${meta.id}"; client = "directory"; image = "rbd/directory";};
services.storage = {
  imports = [top.self.nixosConfigurations.storage-a.config.system.services."ceph-${top.self.idr.meta.roles.storage.id}".idr.ceph.clients.directory.module];
  idr.mesh.id = meta.storageId;
};
```

Keep the same set of password secrets and declarations on every
candidate. A candidate with an older declaration waits for the current
deployment before it can serve. Only the elected machine mounts the image
and serves LDAP. During takeover, new binds wait for the previous owner to
release the image and the new owner to start. The new owner has 240
seconds to become ready, and a running owner as long to recover its
readiness, before it yields to another candidate. Set
`idr.mesh.singleton.healthTimeoutSeconds` on the directory to change
that. Clients should retry by name. Keep the volume configured even when
the last user-managed password is removed. Back up the image and keep the
team input and role secrets. Restoring an older image can restore older
passwords.

To add or replace a candidate, enable the role with the same storage
and verify registration with `idr-mesh status`. To retire the active
candidate, stop `idr-mesh-netns@directory-<role-id>.service`, check that
another machine serves the directory, then disable the role on the old one.

### A local directory

On one machine, join the directory and its applications to the same
private [network namespace](../network/README.md). Omit the mesh IDs
and preshared key. To keep a service ID, set `idr.mesh.enable = false;`.
This example adds a reader to an existing application.

```nix
# In the auth role, config is the machine configuration.
idr.network.namespaces."login-${meta.id}" = {};
system.services = {
  "directory-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.ldap];
    idr.network.join = "login-${meta.id}";
    idr.ldap = {
      domain = "example.com";
      clients.auth.passwords = [{sopsFile = ./auth.enc.json; key = "bind";}];
    };
  };
  "auth-${meta.id}" = {
    imports = [config.system.services."directory-${meta.id}".idr.ldap.clients.auth.module];
    idr.network.join = "login-${meta.id}";
    # ... the application's process and settings
  };
};
```

The reader connects to `localhost`. For user-managed passwords declare a
system user and mount a dedicated local volume that only this instance
uses. Without the mesh there is no failover.

```nix
# In the directory service
idr.ldap.passwordVolume = {user = "directory-${meta.id}"; mount = "/srv/directory-${meta.id}";};
```
