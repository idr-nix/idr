## Automatic disk unlocking

Unlock servers supply disk keys when machines boot into initrd. Server identities
and notification endpoints come from the [team input](../../docs/team-input.md#system-members).
Targets, SSH settings, and encrypted disk keys come from their deploy-rs configurations.

### Register an unlock server

Add a system team member named `<machine-name>-<machine-id>` with the
`unlock-server` group, its notification `hostname` and `port`, and its SSH and age
public keys. Use `ssh_host_ed25519_key_pub_unencrypted` and
`ssh_host_ed25519_key_age_pub_unencrypted` from that server's machine secrets,
and from its lab secrets for the member's `lab` keys.

Update the team input in the affected projects and enter their development
shells. IDR adds unlock-server recipients to `disk-key.enc.json` files. Other
machine secrets and role secrets keep their existing recipients.

### Enable the server

Add the projects to the unlock server's flake inputs. Configure the server
in its role.

```nix
idr.disk-unlock.server = {
  enable = true;
  sources = ["192.0.2.0/24" "2001:db8:1::/64"];
  nodes = [
    top.inputs.project-a.deploy.nodes.machine-a
    top.inputs.project-b.deploy.nodes.machine-b
  ];
};
```

In `sources`, list the addresses or networks the server sees when clients
boot, after any address translation. Use `top.idr-lib.allNetworks` to accept
notifications from any IPv4 or IPv6 address.

The server uses its Ed25519 SSH host identity to decrypt disk keys and
authenticate to initrd. For each entry in `nodes`, it reads the address,
SSH options, initrd port, host-key pin, and disk-key source from the system
profile metadata.
Local VM nodes and machines without SSH-unlock metadata are skipped.

The matching team member supplies the notification port (default: 64998).
`server.member` can select a different team record. IDR publishes that TCP
port to the `idr-disk-unlock` namespace. Notifications can only trigger SSH
callbacks to configured initrd targets. If custom SSH settings require extra
destinations, declare them under `idr.network.namespaces.disk-unlock.links.physical`.

### Client machines

The base preset enables requests automatically when a disk key and team unlock
servers are configured. It authorizes those servers' SSH keys only in initrd.
When the disk asks for a password, the client notifies each server independently.
It retries after 30 seconds by default, or sooner if a link, address or route
changes. Changes during an attempt are grouped with that attempt.
Local QEMU VMs use their runner's automatic unlock instead.

To disable requests for a machine, set `idr.disk-unlock.client.enable = false`.
Use `idr.disk-unlock.client.interval` to change the retry interval in seconds.
[Manual unlocking](../../docs/unlock-disks.md) remains available.

After rotating a target's keys, update the corresponding flake input on the
unlock server and deploy it to load the new disk key and initrd host-key pin.
When rotating an unlock server's host identity, update its team public keys,
refresh disk-key recipients in the client repositories, and deploy the updated
server and client configurations.

For server-side failures, inspect:

```sh
systemctl status idr-disk-unlock.socket
journalctl -u 'idr-disk-unlock-*@*'
```
