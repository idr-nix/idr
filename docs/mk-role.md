## idr-mk-role

Create a role with:

```sh
idr-mk-role some-role
```

This creates the following files in `nix/role/some-role/`:

1. `flake-module.nix` - declares the role's [metadata](#role-metadata) and registers its NixOS module
2. `nixos-module.nix` - the role's options and configuration

It also adds the role importer at `nix/role/flake-module.nix`.

A useful naming pattern is `<environment>-<service>`, such as `stg-backend` and
`live-backend` for roles that configure the same reusable backend module.

Add the role's settings inside the generated `lib.mkIf` block. Enable it in a
machine configuration by the name in its metadata:

```nix
idr.roles.${top.self.idr.meta.roles.some-role.name}.enable = true;
```

### Role metadata

A role declares its ID in its `flake-module.nix`. Declare beside it what
other roles need from this one, such as the mesh ID of each of its services.

```nix
# nix/role/some-role/flake-module.nix
top: {lib, ...}: {
  idr.meta.roles.some-role.id = "0a1b2c3d4e5f";
  idr.meta.roles.some-role.webId = "aaaaaaaaaaaa";
  flake.modules.nixos.role-some-role = lib.modules.importApply ./nixos-module.nix top;
}
```

`idr-mk-role` generates the `id`. The `name` is the role's name with its ID,
here `some-role-0a1b2c3d4e5f`. For each [mesh](../nix/mesh/README.md)
service of the role add its ID as `<service>Id`: twelve random hexadecimal
digits, as `openssl rand -hex 6` prints.

The role reads its own metadata as `meta`. Every name that it claims on the
whole machine ends in its ID, so that roles sharing a machine never claim the
same one: its modular services, network namespaces, mesh templates, plain
systemd units, secrets declared for the machine, users and groups, datasets
and data directories. The unit of this service is
`web-0a1b2c3d4e5f.service`. Where a name must be short, use the first digits
of the ID. What a service declares for itself, such as its secrets and helper
units, has the service's name already.

```nix
# nix/role/some-role/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.some-role;
  cfg = config.idr.roles.${meta.name};
  gateway = top.self.idr.meta.roles.gateway;
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the some-role role";

  config = lib.mkIf cfg.enable {
    system.services."web-${meta.id}" = {
      # ... the application's module and settings
      idr.mesh.id = meta.webId;
      idr.dataDirs.default.path = "/persist/web-${meta.id}";
      idr.mesh.peers.${gateway.gatewayId}.psk = {
        sopsFile = ./gateway-psk.enc.json;
        key = "psk";
        generate.wireguard.psk = true;
      };
    };
  };
}
```

Other roles of the project read `top.self.idr.meta.roles.some-role`, as this
one reads the gateway's ID. A role that shares something of this one on
purpose, such as a network namespace, names it with this role's ID:
`"web-${top.self.idr.meta.roles.some-role.id}"`.

A project that has this one as its input `application` reads
`top.inputs.application.idr.meta.roles.some-role`. This project cannot read
that one's metadata in return: an ID that both need is declared here.

### Optional secrets

If the role needs secrets, add team members who need decryption access to the group
`role-<name>`, here `role-some-role-0a1b2c3d4e5f`, and configure their
`agePublicKey` in the [team input](team-input.md). Machines in the same repository
that enable the role and members of those machines' `host-<machine-name>-<machine-id>`
groups are also included as encryption recipients.

Print the role's name with:

```sh
nix eval --raw .#idr.meta.roles.some-role.name
```

Update the team input:

```sh
nix flake update team
```

Then enter the development shell again. For
[generated secrets](../nix/secrets/README.md#generate-a-sops-value),
the shell initializes missing local values. To supply a credential
yourself, edit the encrypted file.

```sh
sops nix/role/some-role/secrets.enc.json
```

See [runtime secrets](../nix/secrets/README.md) to expose values to services.

### Roles from another repository

Add the role repository as a flake input, for example `application`. Its `idr`
input follows this project's:

```nix
# flake.nix
inputs.application = {
  url = "git+ssh://git@example.com/myorg/application";
  inputs.idr.follows = "idr";
};
```

Append `builtins.attrValues top.inputs.application.modules.nixos` to the machine's
existing `imports`, then enable the role:

```nix
idr.roles.${top.inputs.application.idr.meta.roles.some-role.name}.enable = true;
```

If the role uses secrets, add the machine to the team used by the role repository:

```toml
["<machine-name>-<machine-id>"]
system = true
agePublicKey = "<machine-age-public-key>"
lab.agePublicKey = "<lab-machine-age-public-key>"
groups = ["role-some-role-0a1b2c3d4e5f"]
```

Use `ssh_host_ed25519_key_age_pub_unencrypted` from the machine's `secrets.enc.json`
as `agePublicKey`, and from its `secrets.lab.json` as `lab.agePublicKey`, which
the machine's [lab VM](lab-vms.md) reads the role's lab files with. Update this
entry when the machine's SSH host key rotates.

After publishing the team change, run `nix flake update team` in the role
repository. Re-enter its development shell with an identity that can decrypt the
existing role secrets to update their recipients.

If the machine's SSH host key changed, check that the new recipient replaced the
old one. Updating recipients leaves the SOPS data key unchanged. Rotate it for
each affected role file and stage the file again.

```sh
sops rotate --in-place nix/role/some-role/secrets.enc.json
git add nix/role/some-role/secrets.enc.json
```

Commit and push the changes before replacing any exposed credentials.

Then update the role repository input in the machine repository:

```sh
nix flake update application
```
