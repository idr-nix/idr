## Run lab VMs

A lab VM is a [local VM](local-vms.md) that needs no access to the project's
secrets. Beside each SOPS file it reads a lab file: `secrets.lab.json` for
`secrets.enc.json`. Lab files are in the repository and everyone can decrypt
them, so never write a real secret into one, and give no other file a name
that ends in `.lab.json`, `.lab.yaml` or `.lab.bin`. Everything else is the
machine's own configuration.

Start a machine's lab VM under the name `lab-<machine>`:

```sh
idr -D
idr process start lab-some-machine
ssh lab-some-machine
deploy -s .#lab-some-machine -- -L
```

`idr-mk-images`, `idr-serial` and `idr-vnc` take the same name:

```sh
idr-mk-images lab-some-machine .data/images
idr-serial lab-some-machine
```

Lab VMs have a [network](local-networking.md#network-prefix) and disks of
their own, so a machine's lab VM runs beside its local VM.

Before you work offline, build the lab machine's system once while connected,
as for a [local VM](local-vms.md):

```sh
nix build --no-link .#idr.lab.nixosConfigurations.some-machine.config.system.build.toplevel
```

### Lab values

The development shell creates missing lab values as it creates the project's
[own](../nix/secrets/README.md#generate-a-sops-value), also for someone who
cannot decrypt the project's files. Commit them with the change that declares
the secret. With `CI` set the shell creates none. Create them there, or by
hand, with:

```sh
idr-rotate-keys --initialize --lab
```

A lab value is generated as `generate` says, and a machine gets lab keys as
it gets its own. Three kinds differ:

| Declared | Lab value |
| --- | --- |
| `generate.acme` | A certificate for the same names from the lab root, which every lab machine of every project trusts. No provider is contacted. |
| `generate.script` | None: the script is not run. |
| No `generate` | None. |

Where there is none, set `lab.generate`, or write the value yourself. A lab
machine does not build while a value is missing. The shell names the values
that are missing. It does not evaluate lab machines when it starts: after
you set `lab.generate` for a missing value, or change it or its `rotate`,
run the command above.

```nix
# nix/role/api/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.api;
  cfg = config.idr.roles.${meta.name};
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    idr.secrets."provider-token-${meta.id}" = {
      sopsFile = ./keys.enc.json;
      key = "token";
      lab.generate.random = {};
    };
  };
}
```

```sh
sops edit nix/role/api/keys.lab.json
```

`sops` encrypts a new lab file for everyone. The machines that read it
become its recipients with the next `idr-rotate-keys --initialize --lab`.

The key of the lab root is public too. Trust the lab root on lab machines
only, never on your own computer or in a browser.

### Configure a lab machine

`config.idr.lab.enable` tells a lab machine from the machine itself. Use it
where a lab machine cannot work as the machine does, for example with
another provider for a key that has no lab value:

```nix
# In the assistant role
systemd.services."assistant-${meta.id}".environment.MODEL_URL =
  if config.idr.lab.enable
  then "http://model.mesh:11434"
  else "https://api.example.com";
```

A flake module reads `top.idr-lib.lab.enable`. A module that gives a lab
machine the lab root, to issue certificates there, or the public age key, to
decrypt lab files there, takes them from `top.idr-lib.lab.root` and
`top.idr-lib.lab.age`.

### Rotate lab values

Lab values follow the project's own. When
[`idr-rotate-keys`](key-rotation.md) or
[`idr-update-certs`](../nix/idr/certs/README.md#issue-and-update) replaces a
value, it also replaces the lab value, whatever its date, so that a lab
machine meets the change that its machine meets. Commit the lab files with
the others. After a rotation of a machine's keys, copy them to its lab VM
and deploy it as you do for the machine:

```sh
idr-rotate-keys some-machine
idr-copy-extra-files lab-some-machine
deploy -s .#lab-some-machine -- -L
```

The lab value of a secret that has `lab.generate` and no `generate` has
nothing to follow. The same commands replace it when its own interval has
passed, which `rotate` gives:

```nix
# In the api role
idr.secrets."provider-token-${meta.id}" = {
  sopsFile = ./keys.enc.json;
  key = "token";
  lab.generate.random = {};
  rotate.interval = "30day";
};
```

With `--lab`, or the name of a lab VM, a command replaces lab values alone,
which needs no access to the project's secrets:

```sh
idr-rotate-keys --lab --generated
idr-update-certs --lab
idr-rotate-keys lab-some-machine
```

A certificate from the lab root is valid for three times its `renewAfter`:
90 days by default. Entering the development shell does not renew it.

### Machines in the team

A machine that is a [system member](team-input.md#system-members) of the
team, such as an unlock server or a machine that reads another repository's
role, has the keys of its lab files in the member's `lab` table. Lab machines
read them in place of the member's own. Update both when the machine's host
key rotates.

### Other projects

A lab machine reads the lab files of the machines it names in another
project, through that project's flake input. That project must have its lab
files committed.

Take `inputs` from the arguments of the module in `flake.nix`, as a new
project does, when the project imports a flake module of another project
there:

```nix
outputs = inputs @ {self, ...}:
  inputs.flake-parts.lib.mkFlake {inherit inputs;} (top @ {
    config,
    inputs,
    ...
  }: {
    imports = [inputs.idr.modules.flake.idr inputs.other.modules.flake.role];
  });
```
