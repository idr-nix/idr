## Deploy configuration changes

Use `deploy` from [deploy-rs](https://github.com/serokell/deploy-rs) to update an
[installed machine](installation.md).
IDR creates a deploy node for each machine, using root as the default SSH user:

```sh
deploy -s .#some-machine -- -L
```

`-s` skips the preliminary flake checks; omit it when you want to run them.
`-- -L` enables Nix build logs.

To deploy the machines that a change affects in one run, name them with
`--targets`. The run activates them one after another:

```sh
deploy -s --targets .#some-machine .#other-machine -- -L
```

By default, `deploy` builds locally and copies missing store paths over SSH.
The destination needs no DNS or binary cache access for the copy. If it can
reach its caches, set `flake.deploy.nodes.some-machine.fastConnection = false`
to let it download paths from them. Use `--remote-build` to build on the destination.
Use `--dry-activate` to preview activation, `--test` to activate without updating
the bootloader, or `--boot` to update the boot configuration without switching
the running system.

### Copy extra files

When `idr.preset.base.postFormatFiles` changes, copy those files before deploying:

```sh
idr-copy-extra-files some-machine
deploy -s .#some-machine -- -L
```

This includes new SSH host keys. Unchanged file contents are skipped.

Disk keys are supplied through SOPS during activation.
See [key rotation](key-rotation.md) for the rotation workflow and recovery.

The copy command accepts `--host`, `--user`, and `--port` for connection overrides.

### Local VMs

After [starting the local VM](local-vms.md), deploy to its generated `vm-` node:

```sh
deploy -s .#vm-some-machine -- -L
```

A [lab VM](lab-vms.md) has the node `lab-some-machine`.

### Connection settings and timeouts

Configure the destination in the machine's `flake-module.nix`, as described in
the [installation guide](installation.md#prepare-the-configuration). For example,
set a custom SSH port and allow ten minutes for activation:

```nix
flake.deploy.nodes.some-machine = {
  sshOpts = ["-p" "2222"];
  activationTimeout = 600;
};
```

`activationTimeout` controls how long deploy-rs waits for activation after the
build. With [rolling restarts](../nix/mesh/README.md#health-checks-and-rolling-restarts),
IDR reserves the longest admission timeout among services with `wait = null`
and the longest combined admission and exit wait among those with a positive
`wait`. It adds the mesh verification timeout once and two minutes for
local activation. The standard settings give 12 minutes.

Services with `wait = 0` add no time. If no rolling service needs a wait,
IDR leaves the node timeout to deploy-rs and generated VM nodes default to
600 seconds. An explicit node or flake-wide `activationTimeout` takes
precedence over these defaults. `confirmTimeout` controls the confirmation
window after activation.

A module of the machine can ask for more time, as a
[Kubernetes drain](../nix/kubernetes-drain/README.md#deploy-to-a-worker) does.
The system profile defaults to at least the longest such request. An explicit
`activationTimeout` on the profile, node or flake must cover that minimum.
The command-line `--activation-timeout` overrides the result without this check.

To reserve time for an activation in your own NixOS module, set
`idr.deploy.minimumActivationTimeout` in seconds. If waits run one after
another, allow for their sum. Deploy-rs accepts at most 65,535 seconds.

### Rollback

Deploy-rs enables two rollback mechanisms by default:

- `autoRollback` attempts to reactivate the preceding profile if activation fails.
- `magicRollback` attempts to roll back if activation is not confirmed over SSH.

Deploy-rs confirms activation automatically by reconnecting over SSH.

If an activation fails, the run stops. By default deploy-rs tries to roll
back the failed profile and the profiles already activated in the same run.
Later profiles keep their old configuration. Rollback does not restore
application data. To leave successful profiles on their new generation,
set this inside `perSystem`:

```nix
devshells.default.idr.deploy.rollbackSucceeded = false;
```

For a deliberate rollback from a working deployed generation, connect using the
machine's SSH address and options. For example:

```sh
ssh -p 2222 root@192.0.2.10 'nixos-rebuild switch --rollback --no-reexec'
```
