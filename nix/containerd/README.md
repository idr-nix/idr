## containerd

Use `modules.service.containerd` to run container runtimes as modular
services. A machine can run several, each with its own socket, storage and
versions. The daemon runs as root. Access to its socket gives root on the
machine, so reserve it for trusted clients.

A [Kubernetes worker](../kubernetes-node/README.md) already contains a
configured runtime. Change its settings under
`services.containerd.idr.containerd` of the worker's service.

### Configure a runtime

```nix
# nix/role/jobs/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
disko.devices.zpool.p1.datasets."jobs-${meta.id}".type = "zfs_fs";
system.services."jobs-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.containerd];
  idr.network.placement = "root";
  idr.dataDirs.default = {path = "/p1/jobs-${meta.id}"; requiredMount = true;};
  idr.containerd = {
    metricsPort = 16627;
    settings.debug.level = "warn";
  };
};
environment.systemPackages = [config.system.services."jobs-${meta.id}".idr.containerd.package];
```

As root, run `ctr -a /run/jobs-<role-id>/containerd.sock -n jobs`. In Nix, take
the socket from
`config.system.services."jobs-${meta.id}".idr.containerd.paths.socket`. When
several runtimes run native tasks, give each its own containerd namespace
or cgroup paths.

`settings` holds containerd's own
[version 4 configuration](https://github.com/containerd/containerd/blob/main/docs/man/containerd-config.toml.5.md).
Private values can be [runtime secrets](../secrets/README.md#use-a-secret).
`metricsPort` serves metrics on loopback for
[telemetry](../telemetry/README.md). Runtimes in the same network namespace
need different ports. See [service placement](../network/README.md#place-a-service)
for the choice of namespace.

Images, snapshots and containers are in `/var/lib/jobs-<role-id>`, which
persists across reboots by default. The example places them on a ZFS dataset
through a [data directory](../systemd/README.md#data-directories-of-modular-services).
Choose a snapshotter that supports the filesystem. If you set its
`root_path` to a directory elsewhere, make that directory persistent too.

### Serve Kubernetes clients

Enable the Container Runtime Interface (CRI) for a
[kubelet](../kubelet/README.md#use-your-own-runtime) that you configure
yourself. This runtime joins the network of the existing mesh service
`node-<role-id>`. The [images module](../containerd-images/README.md) supplies the
pause image.

```nix
# In the workers role, whose module takes pkgs as an argument
system.services."runtime-${meta.id}" = {
  imports = with top.inputs.idr.modules.service; [containerd containerd-images];
  idr.network.join = "node-${meta.id}";
  idr.containerd = {
    cri.enable = true;
    metricsPort = 16627;
    settings.plugins."io.containerd.cri.v1.runtime".cni.bin_dirs =
      ["/run/node-${meta.id}/cni/bin" "${pkgs.cni-plugins}/bin"];
  };
};
```

The network provider writes its CNI configuration to
`/etc/cni/runtime-<role-id>` and its plugins to `/run/node-<role-id>/cni/bin`.
Let the provider rotate its own credentials. Device specifications (CDI) go in
`/etc/containerd/runtime-<role-id>/cdi` or `/run/runtime-<role-id>/cdi`. Run
`crictl exec` and other streaming clients in the runtime's network namespace.

CRI pulls images from every registry it reaches. To limit it, declare the
[registries](../containerd-images/README.md#pull-images-from-a-registry) and
set `allowUndeclaredRegistries = false`.

If you also serve CRI over TCP, set `tls_cert`, `tls_key` and `tls_ca` of
`io.containerd.server.v1.grpc-tcp` so that clients need a certificate.

### Monitor the runtime

Set `metricsPort` on the CRI runtime and route its metrics to
[Mimir](../mimir/README.md#rules-and-alerts). The
[default alerts](../telemetry/README.md#alerts) in `idr-containerd` name
the machine and service. Leave `le` and the `exported_*` names available
when choosing telemetry labels.

- `IdrContainerdImagePullsFailing` and `IdrContainerdPodNetworkSetupFailing`
  report repeated image pull or CNI setup failures. Each fires when its
  counter has increased in the last 15 minutes at every evaluation for
  20 minutes. A single failed attempt leaves the alert quiet.
- `IdrContainerdSandboxCreationSlow` and `IdrContainerdContainerStartSlow`
  each look at successful operations in the last 15 minutes. They warn
  when more than 20% of at least ten operations take over five seconds.
  The condition must hold for 15 minutes.

containerd discards events after five minutes without a subscriber. This is
normal for clients that poll. If a client should continuously stream
`GetContainerEvents`, enable the alert for repeated drops in the runtime's
role. It uses the same timing as the failure alerts.

```nix
# In the runtime service
idr.telemetry.alerts.idr-containerd.rules.IdrContainerdEventsDropped.enable = true;
```

### Upgrade with running containers

Containers keep running when you deploy a new `package`, `runc`, setting or
secret, except for the [changes that need a drain](#changes-that-need-a-drain).
The daemon restarts and reconnects to them. A running container keeps the
shim it started with, and containers added to its Pod use the same one. New
Pods and tasks use the new shim. Old and new shims call the deployed runc,
also for `exec` into a running container. IDR keeps old shims in the Nix
store until their last container is gone.

To bring a shim fix to existing containers, replace them.

IDR does not detect a containerd release that cannot recover the running
tasks, or a runc release that cannot manage containers of its predecessor.
In the deployment of such a release, also add or change a value in the
runtime's `idr.drain.triggers`, such as the release's version. The switch
then needs a drain, like the changes below.

A worker in its [own user namespace](../kubernetes-node/README.md#isolation)
starts every container through IDR's build of the runc shim. Use a worker
with `isolation = "host"` for other shims, such as gVisor or Kata
Containers. On the host, IDR's shim handles only
[Nix snapshots](../containerd-images/README.md#share-the-nix-store-with-containers)
and only when every handler for them uses runc's default shim.

### Changes that need a drain

A live switch stops with an error if containers remain and the deployment
changes one of these:

- the sockets, CRI mode, runtime handlers or snapshotters
- the data directory or snapshot storage
- the CNI configuration, or the package or directory of its plugins. A new
  version of the same plugin package is live.
- the network placement or the slice
- the service itself, when you disable or remove it

On Kubernetes workers, the [drain controller](../kubernetes-drain/README.md)
prepares the switch. For [local static Pods](../kubelet/README.md#updates),
deploy `pods = {};` first, or deploy the change with `--boot` and reboot. For
other runtimes:

1. Stop everything that starts containers, including reconcilers, static
   Pods and containerd's own restart policies.
2. Remove the tasks and sandboxes in every containerd namespace. Keep the
   daemon and the CNI provider running until this completes.
3. Deploy, check the runtime and allow new containers again.

To move or rename a runtime, also stop the daemon after the drain and copy
the state you need to the new data directory.

If your scheduler can report that it is paused, have the switch verify it.
In this example, a marker file exists while the scheduler is paused. List
resources of the CNI provider that the cleanup needs in `triggers`, so that
replacing them also requires a drain.

```nix
# In the runtime service
idr.containerd.admissionCheck = ["${pkgs.coreutils}/bin/test" "-f" "/run/node-${meta.id}/paused"];
idr.drain.triggers = ["/run/node-${meta.id}/cni.sock"];
```

See [services with surviving workers](../systemd/README.md#services-with-surviving-workers)
for the rules of such checks.
