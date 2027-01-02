## Run local QEMU VMs

Test configuration and deployment changes in a local VM before applying them to
a server. The VM boots generated disk images, exercising the disk layout and
bootloader. It uses the same NixOS configuration, with local networking and SSH
access activated at runtime.

From the project development shell, start Process Compose and the machine's VM:

```sh
idr -D
idr process start vm-some-machine
```

The first start builds missing disk images. Later starts reuse them; apply
system configuration changes through [deployment](deployment.md#local-vms).

The VM starts without network access, once the
[offline prerequisites](development-services.md#offline-prerequisites) are
in the store. It then builds from source whatever the store lacks of the
machine's own packages, and downloading a missing source needs the network.
Before you work offline, and to take the packages from your binary caches,
build the machine's system once while connected:

```sh
nix build --no-link .#nixosConfigurations.some-machine.config.system.build.toplevel
```

To export a stopped VM in another format, use [image reuse](mk-images.md#reuse-installed-images).
Exporting preserves the VM's source images.

The image-build VM uses 16384 MiB of RAM by default. Set a smaller limit before
starting Process Compose on hosts with less memory:

```sh
env IDR_QEMU_BUILD_MEMORY=4096 idr -D
idr process start vm-some-machine
```

Follow the VM's output, including its serial console:

```sh
idr process logs -f vm-some-machine
```

Use `idr attach` to open the Process Compose terminal UI, or
`idr process stop vm-some-machine` to stop the VM. `idr down` stops all processes
managed by the project.

See [local networking and workspaces](local-networking.md) for host setup and
running separate development environments.

### SSH and disk unlocking

Once Process Compose reports the VM ready:

```sh
ssh vm-some-machine
```

The development shell's SSH wrapper connects as root using a local key encrypted
with the machine's SOPS policy. Your shell must be able to decrypt it. Without
access to the machine's secrets, run its [lab VM](lab-vms.md).

Encrypted disks unlock automatically, including after guest reboots. To disable
this for testing, follow [manual unlocking](unlock-disks.md#local-vms).

### Consoles

Connect to the serial console using the machine name:

```sh
idr-serial some-machine
```

Log in to the installed system as `root`, using `root_password` from
`nix/machine/some-machine/secrets.enc.json`.

Press **Ctrl-Z** to disconnect. Set `IDR_SERIAL_ESCAPE=ctrl-]` to use **Ctrl-]**.

On Linux, enable VNC as shown below, then open its display with:

```sh
idr-vnc some-machine
```

### QEMU settings

Add runner settings to the existing `config` block in `configuration.nix`:

```nix
idr.meta.preset.base.qemu = {
  memorySize = 8192;
  vnc.enable = true;
  options = ["-smp" "4"];
};
```

The VM uses 4096 MiB of RAM by default. Graphics and VNC are disabled by default;
`graphics = true` opens QEMU's graphical window.

After changing runner settings or recreating the machine with
`idr-mk-machine --recreate`, re-enter the development shell, restart
Process Compose, and start the VM again. `--recreate` deletes the VM's
disks of this checkout on this host only: where another host or checkout
has disks of the machine,
[rebuild them with `--force`](#recreate-disks-or-boot-the-installer).

With Process Compose stopped, pass additional QEMU options for its next run:

```sh
env IDR_QEMU_EXTRA_OPTIONS_JSON='["-m","8192","-smp","4"]' idr -D
```

### Recreate disks or boot the installer

To discard the VM's disk contents and rebuild installed images:

```sh
idr process stop vm-some-machine
nix --offline -L run .#vm-some-machine -- --force
```

This runs the rebuilt VM in the current terminal. The runner also accepts
`--build-memory 8192` to set the image-build VM's RAM in MiB, taking precedence
over `IDR_QEMU_BUILD_MEMORY` (default: 16384).

`idr-wipe-local-vm vm-some-machine` stops the VM and clears partition tables
while leaving partition contents in place. Its next start boots the
installer ISO. Follow the [local installation workflow](installation.md#try-installation-in-a-local-vm)
to install through `idr-anywhere`.
