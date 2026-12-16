## containerd

Use `modules.service.containerd` to run container runtimes as modular
services. A machine can run several, each with its own socket, storage and
versions. The daemon runs as root. Access to its socket gives root on the
machine, so reserve it for trusted clients.

### Configure a runtime

```nix
# In the role's NixOS module
top: {config, ...}: {
  system.services.jobs = {
    imports = [top.inputs.idr.modules.service.containerd];
    idr.network.placement = "root";
    idr.dataDirs.default = {path = "/p1/jobs"; requiredMount = true;};
    idr.containerd = {
      metricsPort = 16627;
      settings.debug.level = "warn";
    };
  };
  environment.systemPackages = [config.system.services.jobs.idr.containerd.package];
}
```

As root, run `ctr -a /run/jobs/containerd.sock -n jobs`. In Nix, take the
socket from `config.system.services.jobs.idr.containerd.paths.socket`. When
several runtimes run native tasks, give each its own containerd namespace
or cgroup paths.

`settings` holds containerd's own
[version 4 configuration](https://github.com/containerd/containerd/blob/main/docs/man/containerd-config.toml.5.md).
Private values can be [runtime secrets](../secrets/README.md#use-a-secret).
`metricsPort` serves metrics on loopback for
[telemetry](../telemetry/README.md). Runtimes in the same network namespace
need different ports. See [service placement](../network/README.md#place-a-service)
for the choice of namespace.

Images, snapshots and containers are in `/var/lib/jobs`, which persists
across reboots by default. The example places them on a ZFS dataset through
a [data directory](../systemd/README.md#data-directories-of-modular-services).
Choose a snapshotter that supports the filesystem. If you set its
`root_path` to a directory elsewhere, make that directory persistent too.

### Serve Kubernetes clients

Enable the Container Runtime Interface (CRI) for a
[kubelet](../kubelet/README.md) that you configure yourself. This runtime
joins the network of the existing mesh service `node`. The
[images module](../containerd-images/README.md) supplies the pause image.

```nix
# In the role's NixOS module
top: {pkgs, ...}: {
  system.services.runtime = {
    imports = with top.inputs.idr.modules.service; [containerd containerd-images];
    idr.network.join = "node";
    idr.containerd = {
      cri.enable = true;
      settings.plugins."io.containerd.cri.v1.runtime".cni.bin_dirs =
        ["/run/node/cni/bin" "${pkgs.cni-plugins}/bin"];
    };
  };
}
```

The network provider writes its CNI configuration to `/etc/cni/runtime` and
its plugins to `/run/node/cni/bin`. Let the provider rotate its own
credentials. Device specifications (CDI) go in `/etc/containerd/runtime/cdi`
or `/run/runtime/cdi`. Run `crictl exec` and other streaming clients in the
runtime's network namespace.

If you also serve CRI over TCP, set `tls_cert`, `tls_key` and `tls_ca` of
`io.containerd.server.v1.grpc-tcp` so that clients need a certificate.

### Upgrade with running containers

Containers keep running when you deploy a new `package`, `runc`, setting or
secret, except for the [changes that need a drain](#changes-that-need-a-drain).
The daemon restarts and reconnects to them. A running container keeps the
runc and shim it started with, and containers added to its Pod use the same
ones. New Pods and tasks use the new versions. IDR keeps the old versions in
the Nix store until their last container is gone.

To bring a runc or shim fix to existing containers, replace them. Drain the
runtime before an upgrade to a containerd release that cannot recover the
running tasks. IDR does not detect this incompatibility.

### Changes that need a drain

A live switch stops with an error if containers remain and the deployment
changes one of these:

- the sockets, CRI mode, runtime handlers or snapshotters
- the data directory or snapshot storage
- the CNI configuration or plugin directories
- the network placement
- the service itself, when you disable or remove it

To prepare the switch:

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
# In the role's NixOS module
{pkgs, ...}: {
  system.services.runtime.idr = {
    containerd.admissionCheck = ["${pkgs.coreutils}/bin/test" "-f" "/run/node/paused"];
    drain.triggers = ["/run/node/cni.sock"];
  };
}
```

See [services with surviving workers](../systemd/README.md#services-with-surviving-workers)
for the rules of such checks.
