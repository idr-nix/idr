## Mesh operations

Run these commands as root on a mesh host. See the [service mesh guide](../nix/mesh/README.md)
for setup.

### Check a host

```sh
idr-mesh status
```

Check that each serving workload is active and registered (`instance` is
set), with its applied revision equal to its discovered revision and its
`deniedServices` empty. A [singleton standby](../nix/mesh/README.md#a-single-active-instance)
has its namespace up but stays inactive and unregistered.
Every [attached instance](../nix/mesh/README.md#attach-an-existing-namespace)
under `attachments` should have empty `issues`.

### Signed access

With [signed access](../nix/mesh/README.md#signed-access), check the
deployed generation and the agent's publication on the machine.

```sh
jq '.declarations[].envelope.payload | fromjson' /etc/idr-mesh/access.json
journalctl -u idr-mesh-agent.service -b
```

On the controller, check `journalctl -u idr-etcd-rbac-main.service -b`
for the account and disposition of its request. Substitute your cluster
name for `main`. A rejected request leaves the last accepted permissions
in place, subject to revocation and any minimum generation.

By default a machine can restore an earlier declaration signed by a
trusted key. This also means the holder of an old signed configuration
can recover its former access. To disallow permission rollback for every
enrolled account, set `idr.etcd.clusters.main.rbac.mesh.allowRollback = false;`
on the controller. To prevent rollback below generation 42 for just one
account, set `idr.etcd.clusters.main.rbac.mesh.minimumGeneration.mesh-beta = 42;`.

An operator with administrative `etcdctl` access to the controller's cluster
can inspect the accepted grant and raise the floor without a deployment.
Use the machine's mesh prefix and ID from the first command.

```sh
base=/idr/mesh/fd5a:1c3e:9b27/access/bbbbbbbbbbbb
etcdctl get "$base/accepted" --print-value-only | jq '{grant, floorGeneration}'
etcdctl put "$base/floor" 42
```

A floor of 42 still permits generation 42. Raising it above the current
generation withdraws the machine's service permissions until it submits
a qualifying declaration. Lowering the setting does not lower a recorded
floor. After a complete reset of mesh etcd, the controller restores
configured minimums and agents republish their deployed declarations.
The previous high-water marks and manually recorded floors are lost.

### Follow a rolling restart

For a workload with
[rolling restarts](../nix/mesh/README.md#health-checks-and-rolling-restarts),
check the application and the host's rollout logs. Here the workload is
`orders`, whose unit is `orders-<role-id>`.

```sh
idr-mesh status | jq '.workloads["orders-<role-id>"] | {ready, checks, roll, rollout}'
journalctl -u orders-<role-id>.service -u idr-mesh-drain@orders-<role-id>.service \
  -u idr-mesh-verify.service -u idr-mesh-roll-retry.service
```

`roll.phase` is `waiting` until the workload gets its turn, then `draining`,
`starting` and `ready`. During `starting`, the old process may still be
finishing work. If the restart is canceled, `roll.phase` is `failed` and
`roll.reason` tells why.

With a numeric `idr.mesh.rolling.wait`, the switch can finish while the
restart is pending. Check `idr-mesh-verify.service` for the switch's
decision and `idr-mesh-roll-retry.service` for background retries.
`rollout.current` is true once the workload runs the deployed definition
and serves.

### Rotate a mesh agent's etcd password

For a SOPS password, use [key rotation](key-rotation.md#generated-secrets)
and deploy the RBAC controller and agents in any order within
`idr.mesh.etcd.<cluster>.passwordOverlap` (one day by default).
If the agent deploys first it can use the previous password. If the
controller deploys first the old password works on the second login.
After the overlap both logins use the current password. Set the interval
to zero to withdraw a password immediately.

With a runtime file supplied separately on each machine, coordinate
the change yourself. New registrations and lease renewal can pause while
the passwords differ.

### Withdraw a machine's registrations

Each mesh login starts at `registrationEpoch = 0`. The RBAC controller
grants it its own range for registration proofs. Peers retain links
through an ordinary loss of registration, including when the owner is offline.

Peers reject registrations without proofs by default. To upgrade a
legacy mesh without losing links, use two deployments.

1. Set `acceptLegacyRegistrations = true` in the
   [mesh configuration](../nix/mesh/README.md) of every machine. Remove any
   explicit `registrationEpoch = null`. Deploy the machines and their RBAC
   controller together.
2. Once every machine has switched and its workloads have registered again,
   remove `acceptLegacyRegistrations` and deploy again. Protection requires
   this last step.

To postpone the migration, set `registrationEpoch = null` on every machine
of the mesh before upgrading.

If a machine is lost, replace its mesh etcd password with a fresh one,
increase its `registrationEpoch`, and set `passwordOverlap = 0` in the same
deployment. Replace the other credentials it held too. Deploy the new
configuration to the RBAC controller and the trusted machines only.
Every machine sharing the affected login loses its old links until it
registers with the new credentials. A disconnected peer learns about
the withdrawal when it can reach mesh etcd again.

Keep the increased epoch across rollbacks. After the old password would
have expired, restore the usual overlap for routine rotation. If you
remove an account, use a higher epoch to bring its name back.

### Rotate a PSK

Declare the PSK once with `generate.wireguard.psk = true;` and share
[the peer module](../nix/mesh/README.md) with the other service. Run
[`idr-rotate-keys --generated`](key-rotation.md#generated-secrets) in the
owning project or update a manual PSK in SOPS. Deploy both services in
any order. Links keep the previous key until both ends have the new one.

### Revoke a peer link

Remove the peer from `idr.mesh.peers` of either service and deploy its machines.
Both ends drop the link.

This removes the link for every instance of the service. To cut off one
machine while keeping the service, [withdraw its registrations](#withdraw-a-machines-registrations).
Changing the password alone leaves existing links in place. For a Kubernetes
worker, follow [A stolen machine](../nix/kubernetes-enrollment/README.md#a-stolen-machine)
for the cluster changes and the extra steps on a legacy mesh without proofs.

### Where state lives

| Path | Contents |
|---|---|
| `/var/lib/idr-mesh-agent` | Each workload's instance ID and registration journal |
| `/var/lib/idr-mesh-psk` | Each workload's PSK key stores |
| `/var/lib/idr-mesh-declarations` | When each instance first saw each of its declarations |
| `/run/idr-mesh-agent` | Peer snapshots and unhealthy endpoints |
| `/run/idr-mesh-transport` | How to reach the stable addresses of the peers' machines |
| `/run/idr-mesh-apply`, `/run/idr-mesh-netd` | netd's applied state and published status |
| `/run/idr-mesh-attachments` | Each attached instance's record, and its state for the runtime under `views` and `trust` |
| `/run/idr-network/wireguard` | The attached instances' interfaces, whose peers follow machine connectivity |
| `/run/idr-mesh-keys` | WireGuard keys, new after a reboot or recreation of the mesh namespace |
| `/run/idr-mesh-metrics` | The mesh's metrics, on a machine with a telemetry collector |
| `/run/idr-mesh-readiness` | Each workload's latest health check results |
| `/run/idr-mesh-roll` | Each workload's latest rolling restart |
