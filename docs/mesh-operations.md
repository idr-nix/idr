## Mesh operations

Run these commands as root on a mesh host. See the [service mesh guide](../nix/mesh/README.md)
for setup.

### Check a host

```sh
idr-mesh status
```

Every workload should be active, and every up one registered, with its applied
revision equal to its discovered revision and its `deniedServices` empty.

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
`orders`.

```sh
idr-mesh status | jq '.workloads.orders | {ready, checks, roll, rollout}'
journalctl -u orders.service -u idr-mesh-drain@orders.service \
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

### Rotate a PSK

Declare the PSK once with `generate.wireguard.psk = true;` and share
[the peer module](../nix/mesh/README.md) with the other service. Run
[`idr-rotate-keys --generated`](key-rotation.md#generated-secrets) in the
owning project or update a manual PSK in SOPS. Deploy both services in
any order. Links keep the previous key until both ends have the new one.

### Revoke a peer link

Remove the peer from `idr.mesh.peers` of either service and deploy that machine.
Both ends drop the link.

### Where state lives

| Path | Contents |
|---|---|
| `/var/lib/idr-mesh-agent` | Each workload's instance ID and registration journal |
| `/var/lib/idr-mesh-psk` | Each workload's PSK key stores |
| `/var/lib/idr-mesh-declarations` | When each instance first saw each of its declarations |
| `/run/idr-mesh-agent` | Peer snapshots and unhealthy endpoints |
| `/run/idr-mesh-transport` | How to reach the stable addresses of the peers' machines |
| `/run/idr-mesh-apply`, `/run/idr-mesh-netd` | netd's applied state and published status |
| `/run/idr-mesh-keys` | WireGuard keys, new on each boot or stop |
| `/run/idr-mesh-metrics` | The mesh's metrics, on a machine with a telemetry collector |
| `/run/idr-mesh-readiness` | Each workload's latest health check results |
| `/run/idr-mesh-roll` | Each workload's latest rolling restart |
