## Server presets and NixOS containers

Machines created by [`idr-mk-machine`](../../docs/mk-machine.md) already import
`inputs.idr.modules.nixos.preset`. It supplies the base server configuration,
persistent storage settings, and defaults for NixOS containers.

The examples below show optional settings to add to a machine's
`configuration.nix` or a role's NixOS configuration.

### Base preset

The generated configuration sets `idr.preset.base.id`, which enables the base
preset. It also sets `idr.preset.base.defaultSopsFile` to the machine's
`secrets.enc.json`.

The defaults include systemd-networkd with DHCP, nftables, key-based SSH access,
declarative users, ZFS scrubbing, and Podman. The initrd configures
the uplink in the root namespace for SSH disk unlock on port `2222`. After
unlock, IDR forwards the SSH ports from `physical` to OpenSSH in root,
preserving client addresses. Management access does not wait for application
gateways. OpenSSH allows 30 seconds to authenticate and 10 unauthenticated
connections per source IP (`services.openssh.settings.LoginGraceTime` and
`PerSourceMaxStartups`). Authenticated sessions run in root.

On the host, an account sees only its own processes in `/proc`
(`hidepid=2`), and `systemctl status` shows it no processes of a unit. Root
and the `proc` group see all of them: use `sudo systemctl status <unit>`,
and add a trusted service to the group with
`SupplementaryGroups = ["proc"]`. Keep secrets out of command lines all the
same: the restriction does not apply inside NixOS containers or in units
that get a `/proc` of their own.

The preset runs the [time service](../time/README.md) as
`system.services.clock`. It disables `systemd-timesyncd` and uses NTP
servers from networkd, including DHCP. If the network provides none,
configure `system.services.clock.idr.time.servers` or a mesh gateway.
MicroVMs take time from their host by default. NixOS containers share the
host clock. Set `idr.preset.base.clock.enable = false` if another service
manages the clock.

Set `services.openssh.startWhenNeeded = true` to listen directly in
`physical`, for example if the link from root uses asymmetric routing.
IDR also uses socket activation for explicit `services.openssh.listenAddresses`,
`openFirewall = false`, an enabled Fail2ban SSH jail or disabled nftables.
In that mode `systemd.sockets.sshd.socketConfig.MaxConnectionsPerSource`
limits each source to 10 connections including authenticated ones.

With `services.openssh.openFirewall` enabled, both modes accept connections
from all IPv4 and IPv6 addresses by default. To restrict management SSH,
list the source networks, including those of your deployment hosts.

```nix
idr.network.physical.ssh.sources = ["192.0.2.0/24" "2001:db8:1::/64"];
```

This setting applies to the physical namespace. Initrd SSH is unchanged.

Use [`idr.network.namespaces.root.links.physical`](../network/README.md#route-traffic)
to route traffic or publish gateway ports from root.
Root SSH access is controlled through the [team configuration](../../docs/team-input.md#ssh-access).
A [telemetry collector](../telemetry/README.md) receives these journals:

- SSH, as the source `ssh`.
- networkd, resolved, the WPA supplicant and the units that configure
  `physical`, as the source `network`.

With a collector, the source `network` also has the interface, socket and
connection-tracking statistics of the namespaces `physical` and root. A
node_exporter in each namespace serves them on `127.0.0.1`, port `1010` in
`physical` and `1011` in root. Their series carry `endpoint="physical"` and
`endpoint="root"`.

Wi-Fi interfaces move together with their radio. Use
`idr.network.physical.excludedInterfaces` for private interfaces such as a
hotspot on the same radio, or for devices such as USB gadgets that stay in root.
IDR places the auto-detecting NixOS WPA supplicant in `physical`. Configure
per-interface supplicants or other Wi-Fi managers for that namespace when using
them with moved radios.

Set `idr.network.physical.liveMigration = true` for a one-time live switch
from the root network. Run the switch locally (for example in tmux). Moving
the uplink can interrupt SSH. The oneshot preserves the workload namespaces
and can be disabled after the switch. With its default of `false`, use a boot
deployment for the initial cutover.

For an on-screen unlock keyboard in a systemd initrd without Plymouth, set
`boot.initrd.unl0kr.enable = true;`. Touchscreen drivers must be available in
the initrd.

Use the regular NixOS options to change these defaults. For example, to disable
Podman:

```nix
virtualisation.podman.enable = false;
```

If you only need individual IDR service modules, set
`idr.preset.base.enable = false`.

For software difficult to package in Nix, use
`virtualisation.oci-containers.containers` to run an OCI image.
For workloads that require a separate kernel, a separately configured microVM
is another option.

### Persistent data

The default machine template resets the root filesystem on every boot, using
`idr.preset.impermanence.rootDataset = "p1/local/root"`. Files that must survive
a reboot are stored under `/persist` or on separately mounted persistent
filesystems.

The generated `p1` pool enables POSIX access control lists (ACLs) on its
root dataset. Child filesystems inherit these settings. For a custom layout,
set the properties once in the machine's `config/disko.nix`.

```nix
{
  disko.devices.zpool.p1.rootFsOptions = {
    acltype = "posixacl";
    xattr = "sa";
    dnodesize = "auto";
  };
}
```

Use a separate ZFS dataset when a workload needs its own snapshots or
filesystem properties. ZFS mounts a child dataset under its parent's
mountpoint by default. If a pool is used only for native ZFS mounts, list
it in `boot.zfs.extraPools` so NixOS imports it at boot. A modular service
that supports `idr.dataDirs.default.path` can use the mounted dataset or a directory
under `/persist`. [Service data directories](../systemd/README.md#data-directories-of-modular-services)

The base preset enables `disko-zfs` for Disko ZFS pools. Deployments create
missing filesystem datasets and apply configured properties. Undeclared datasets
are retained, but undeclared properties on managed datasets may be reset.
ZVOLs are created by Disko during installation. Set `disko.zfs.enable = false`
to disable dataset management during deployments.

IDR uses [Impermanence](https://github.com/nix-community/impermanence) to make
files and directories stored under `/persist` available at their usual paths.
The preset already preserves `/etc/machine-id`, `/var/log`, `/var/lib/nixos`,
`/var/lib/systemd/timers`, so that a persistent timer runs what it missed,
`/var/lib/systemd/coredump`, and `/var/lib/containers`. Managed SSH host keys are
stored directly under `/persist/etc/ssh`; see [key rotation](../../docs/key-rotation.md).

Add persistence entries for application data. For example, if the service of a
[role](../../docs/mk-role.md#role-metadata) runs as `my-app-<role-id>` and
stores data in `/var/lib/my-app-<role-id>`:

```nix
# nix/role/my-app/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
environment.persistence."/persist".directories = [
  {
    directory = "/var/lib/my-app-${meta.id}";
    user = "my-app-${meta.id}";
    group = "my-app-${meta.id}";
    mode = "0700";
  }
];
```

The service must define the `my-app-<role-id>` user and group. To use a
persistence directory other than `/persist`, set
`idr.preset.impermanence.persistDir` and configure its filesystem too.

For a custom ZFS layout, set `idr.preset.impermanence.rootDataset` to the
dataset mounted at `/`. Mount `/nix` and the persistence directory on other
filesystems.

For Btrfs, set `idr.preset.impermanence.rootSubvolume` to the top-level subvolume
mounted at `/`, such as `@root`. It is recreated at boot. Keep `/nix` and the
persistence directory on separate subvolumes or filesystems.
The [microVM template](../../docs/microvm.md) configures this layout automatically.

With other root filesystems, disable `idr.preset.impermanence.enable` and
configure persistence and root reset separately.

### Additional local addresses

Use `idr.preset.loopback.addresses` to add addresses that services can bind to.
For example:

```nix
idr.preset.loopback.addresses = [
  "192.0.2.20/32"
  "2001:db8::20/128"
];
```

These addresses are assigned to `idr-lo`. Only the machine itself reaches
them: IDR drops traffic to them that arrives on another interface.

### NixOS containers

Define containers through the regular [NixOS container
options](https://nixos.org/manual/nixos/stable/#ch-containers).

With the host's base preset enabled, IDR imports its modules into each container
and enables the base settings, excluding host-specific hardware and SSH setup.
Containers start automatically, share the host network by default, and use
`privateUsers = "no"`. A container given by `flake` or `path` runs its own
system without IDR's modules; set `path` with `lib.mkForce`. After changing
`flake`, run `nixos-container update <name>` on the host: a deployment does
not build the new reference.

Treat these defaults as configuration separation, not as a security boundary.

For example, this adds a container serving a page at `http://127.0.0.1:8080` on
the host:

```nix
# nix/role/my-app/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
containers."app-${meta.id}" = {
  config = {pkgs, ...}: {
    system.stateVersion = "26.11";
    services.nginx = {
      enable = true;
      virtualHosts.localhost = {
        listen = [
          {
            addr = "127.0.0.1";
            port = 8080;
          }
        ];
        root = pkgs.writeTextDir "index.html" "Hello from a container";
      };
    };
  };
};
```

Use `bindMounts` to expose the host's dataset at the path the container
uses. With the generated `p1` pool, ZFS mounts `p1/my-app-<role-id>` at
`/p1/my-app-<role-id>` on the host. This declaration makes it writable at
`/var/lib/my-app` inside the container.

```nix
# nix/role/my-app/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
disko.devices.zpool.p1.datasets."my-app-${meta.id}".type = "zfs_fs";

# In the container above
bindMounts."/var/lib/my-app" = {
  hostPath = "/p1/my-app-${meta.id}";
  isReadOnly = false;
};
```

Set the data directory's ownership for the application's user and group.

Containers inherit the host's SOPS secrets and `idr.secrets` definitions.
The host's [OIDC token files](../oidc-tokens/README.md), their aliases
and secrets generated from them stay on the host. Declare a token in
the container if it needs one.
For secrets without published history, each container keeps its own
[previous values](../secrets/README.md#keep-the-previous-value-during-rotation)
under `/var/lib/nixos/idr-container-secrets/<name>` on the host. When
removing or renaming a container, remove its history directory too.
The host's private SSH keys from `sops.age.sshKeyPaths` are mounted read-only into
each container, except one given by `flake`, to decrypt those secrets. See [runtime secrets](../secrets/README.md)
for configuration.

With `privateUsers = "no"` and `privateNetwork = false`, IDR reloads container
configuration changes without a restart when possible. Set
`idr.preset.base.reloadContainersWhenPossible = false` to use the upstream update
behavior.

The host keeps each container's journal in
`/var/log/idr-containers/<name>`. To read it on the host, run
`journalctl --directory=/var/log/idr-containers/<name>`. The telemetry
collector takes it as the source `container-<name>`. That source also has the
journal of the container's unit on the host and the profiles of the
container's processes. The container's hostname can differ from its name.

The container's machine ID comes from the machine's `idr.preset.base.id` and
the container's name. It stays the same when the host resets the container's
root, so journald in the container applies its retention across boots. When
you remove or rename a container, remove its directory too: no journald
manages it any more.

A container's console output also reaches its unit's journal on the host. If
an application sends the same message to its journal and to the console, the
two entries have different `job` labels.
