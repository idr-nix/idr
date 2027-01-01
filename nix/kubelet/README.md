## Kubelet

A [Kubernetes worker](../kubernetes-node/README.md) runs a kubelet and
configures its Node name, credentials and runtime. Give that kubelet further
settings in `services.kubelet.idr.kubelet` of the worker. Import
`modules.service.kubelet` yourself only to
[combine it with another runtime or CNI](#use-your-own-runtime).

For an application that has to start on one machine without a cluster, use
[local-only static Pods](#local-only-static-pods).

### Settings

`settings` takes the fields of the upstream
[KubeletConfiguration](https://kubernetes.io/docs/reference/config-api/kubelet-config.v1beta1/),
including `featureGates`. `flags` takes command-line options without the
leading `--`:

```nix
# In the pool service of the workers role
services.kubelet.idr.kubelet = {
  settings = {
    maxPods = 80;
    systemReserved = {cpu = "500m"; memory = "1Gi";};
  };
  flags.node-labels = "example.org/site=east";
};
```

Kubelet writes its settings to the journal, so keep secrets out of them.

#### Resources

Kubelet offers its cluster what the limits of its slice and the slices around
it leave of the machine: `MemoryMax`, `CPUQuota` and `AllowedCPUs`, for
example `idr.slice.settings.MemoryMax = "45%";` on the worker. It reads them at
each start. `systemReserved` and `kubeReserved` subtract further what the
kubelet and its runtime need, and without such limits, the other services and
workers on the machine. With a static CPU or memory manager, reserve that
resource yourself. A slice limit on it does not count. With
`reservedSystemCPUs`, those CPUs are the entire CPU reservation, even
without the static CPU manager.

Kubelet refuses to start on a machine with active swap, which the default
[disk layout](../../docs/mk-machine.md) has. With `failSwapOn = false`, the
default of workers and local-only static Pods, it starts, and Pods run without
swap by default.

If the slice restricts devices, allow `/dev/kmsg r` and, for statistics on
ZFS, `/dev/zfs rw`. For device plugins, also match the devices that a plugin
advertises to the worker's [PCI assignments](../pci/README.md).

#### CPU and memory managers

With `cpuManagerPolicy = "static"`, reserve CPUs for the system with
`reservedSystemCPUs` or a CPU quantity in `settings`. With
`memoryManagerPolicy = "Static"`, distribute the reserved memory over the NUMA
nodes in `reservedMemory`. Its sum must equal the memory in `systemReserved`
and `kubeReserved` plus the hard eviction threshold.

A change of the policy, its options or these reservations
[drains](#drain-and-move) the worker, and kubelet then starts with new
assignments.

### Use your own runtime

A kubelet needs a CRI v1 runtime with systemd cgroups, a CNI and a network
namespace. In this example the mesh workload `east` provides the network and
`east-runtime` is an existing [containerd service](../containerd/README.md#serve-kubernetes-clients).
The workers role assigns the node address, configures the CNI and grants the
kubelet access to the API. It declares the mesh ID of `east` in its
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/workers/flake-module.nix
idr.meta.roles.workers.eastId = "e5e5e5e5e5e5";
```

```nix
# In the workers role
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.workers;
  cfg = config.idr.roles.${meta.name};
  rt = config.system.services."east-runtime-${meta.id}";
  kl = config.system.services."east-kubelet-${meta.id}".idr.kubelet;
  runtime = "${rt.systemd.unitName}.service";
  placement = {
    idr.network.join = config.system.services."east-${meta.id}".systemd.unitName;
    idr.slice = {enable = true; name = "east\\x2d${meta.id}";};
  };
  leaf = sopsFile: {
    cert = {inherit sopsFile; key = "cert";};
    certKey = {inherit sopsFile; key = "key";};
  };
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services = {
      "east-runtime-${meta.id}" = {
        # ... its containerd settings
        imports = [placement];
        idr.sharedMounts = kl.runtimeMounts;
        idr.drain.triggers = kl.drainTriggers;
      };
      "east-kubelet-${meta.id}" = {
        imports = [placement top.inputs.idr.modules.service.kubelet];
        systemd.service = {wants = [runtime]; after = [runtime];};
        idr.kubelet = {
          nodeName = "east.${meta.eastId}.mesh";
          nodeIPs = ["172.22.0.2"];
          credentials = {
            api = {
              server = "https://${top.self.idr.meta.roles.control.apiId}.mesh:6443";
              caFile = ./api-ca.pem;
              client = leaf ./east-bootstrap.enc.json;
            };
            clientCAFile = ./kubelet-callers.pem;
            serving = leaf ./east-serving.enc.json;
            issuers = {client = ./node-client-ca.pem; serving = ./node-serving-ca.pem;};
          };
          settings = {
            containerRuntimeEndpoint = "unix://${rt.idr.containerd.paths.socket}";
            enableServer = true;
            address = "::";
            clusterDomain = "cluster.local";
            clusterDNS = ["10.96.0.10"];
            systemReserved = {cpu = "500m"; memory = "1Gi";};
          };
        };
      };
    };
  };
}
```

Both services must share the network namespace and the slice. The runtime
needs `runtimeMounts` to see Pod volumes, and `drainTriggers` so that a switch
does not change the kubelet's identity or policies under running Pods. Each
worker on a machine needs its own runtime, slice and Node name.

`enableServer` opens TCP 10250 for logs and exec. Grant it to the API servers
and configure their [access to kubelets](../kubernetes-pki/README.md#api-server-access-to-kubelets).
The serving certificate must cover the address that they use, here the Node
name.

List one node IP per family in `nodeIPs` and the cluster DNS addresses in
`clusterDNS`, with the cluster's primary family first. The addresses must
exist in the network namespace before kubelet starts.

#### Name and addresses from a file

If the parent learns the Node name or addresses only at startup, set
`identityFile` in place of `nodeName` and `nodeIPs`. Order kubelet after the
service that writes the file. Write it as root with mode `0600` and replace
it by renaming:

```json
{"version":1,"nodeName":"east.e5e5e5e5e5e5.mesh","nodeIPs":["172.22.0.2","fd31:1::2"]}
```

The name must be a mesh instance name. Kubelet reads the file at each start,
so restart it when an address changes. The Node name must stay the same as long
as kubelet keeps its state.

#### Credentials

Kubelet uses separate keys as a client of the API and for its own HTTPS
server. The API needs Node authorization, RBAC and NodeRestriction. See
[Kubernetes PKI](../kubernetes-pki/README.md) for the issuers.

- By default, `api.client` is a bootstrap certificate with the CN
  `system:node:<nodeName>` and no organizations. Kubelet enrolls with it and
  then rotates its own client key. Grant enrollment for all such
  Nodes together with `top.idr-lib.kubernetes.enrollmentBindings`. Keep the
  bootstrap certificate available for recovery.
- To enroll with a ServiceAccount token, set `api.tokenFile` in place of
  `api.client`. The file must also be readable on offline restarts.
- With `mode = "preissued"`, `api.client` is the final certificate with the
  same CN and the organization `system:nodes`. No signer in the cluster is
  needed. Replace it and `serving` before they expire.

Without `mode = "preissued"`, `issuers` are the bundles of the authorities
that sign the certificates which kubelet requests. Add an authority to them
before the cluster signs with it. When one of its certificates has an
authority that they do not contain, as after its replacement for a leak,
kubelet sets it aside and enrolls again. With
[telemetry](../telemetry/README.md), it alerts when such a certificate is
missing or about to expire, or is set aside again and again.

Without `serving`, kubelet requests a certificate from the cluster. Approve
these requests only after checking the requester and every requested address.
For a serving certificate from SOPS, keep `sops.keepGenerations = 1` to let
kubelet reload it in place. If you retain old generations, IDR restarts kubelet
when the certificate or key changes.

#### Budgets from a file

A parent can supply `systemReserved`, `kubeReserved`, `maxPods` and
`podPidsLimit` at runtime, for example from a
[drain controller's bundle](../kubernetes-drain/README.md#deploy-to-a-worker). Point
`flags.config-dir` to a root-owned directory with KubeletConfiguration files
in JSON, named `*.conf`. Restart kubelet after changing them.

```nix
# In the east-kubelet service
idr.kubelet = {
  flags.config-dir = "/run/east-${meta.id}/budget";
  budgetSource = pkgs.writeTextDir "worker.conf" (builtins.toJSON {
    apiVersion = "kubelet.config.k8s.io/v1beta1";
    kind = "KubeletConfiguration";
    systemReserved = {cpu = "500m"; memory = "2Gi";};
  });
  requiredReservations = ["cpu" "memory"];
};
```

`budgetSource` is the directory in the Nix store that the parent selects next.
IDR checks before deployment that it reserves the required resources, without
restarting kubelet.

#### Drain and move

Restarting kubelet keeps its Pods running. A switch that would disrupt them is
blocked while kubelet is active. First cordon and drain the Node, with CNI and
CSI still running, then stop kubelet and check the runtime for remaining
work. To automate this, supply a
[drain check](../systemd/README.md#services-with-surviving-workers).

Keep the Node name with `/var/lib/idr-kubelet/<unit>`, which holds the
enrolled keys, Pod volumes and manager state. IDR preserves it across reboots.

### Local-only static Pods

Import `modules.service.local-pods` for an application that must start on its
machine without a cluster or network. It runs its own kubelet and containerd
and reads the Pods from the machine's configuration.

These Pods are unknown to Kubernetes. They have no Node, API access,
cluster DNS, Services or mesh, and `kubectl` does not show them. Every machine
that enables the role runs its own copy, and nothing moves it elsewhere during
maintenance or an outage. A Kubernetes worker can run beside it.

```nix
# In the cabinet role
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.cabinet;
  cfg = config.idr.roles.${meta.name};
  archive = pkgs.dockerTools.buildImage {
    name = "idr.invalid/cabinet";
    config.Entrypoint = [
      "${pkgs.busybox}/bin/busybox" "httpd" "-f"
      "-p" "127.0.0.1:8080" "-h" "${pkgs.writeTextDir "index.html" "ready"}"
    ];
  };
  image = "${archive.imageName}:${archive.imageTag}";
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services."cabinet-${meta.id}" = {config, ...}: {
      imports = [top.inputs.idr.modules.service.local-pods];
      idr.local-pods = {
        images.${image} = archive;
        secrets.password = {
          source = {sopsFile = ./cabinet.enc.json; key = "password";};
          user = 65532;
        };
        pods.status.spec = {
          hostNetwork = true;
          dnsPolicy = "Default";
          volumes = [{
            name = "password";
            hostPath = {path = config.idr.local-pods.secrets.password.path; type = "File";};
          }];
          containers = [{
            name = "web";
            inherit image;
            imagePullPolicy = "Never";
            securityContext = {
              runAsUser = 65532;
              allowPrivilegeEscalation = false;
              capabilities.drop = ["ALL"];
            };
            volumeMounts = [{name = "password"; mountPath = "/run/password"; readOnly = true;}];
          }];
        };
      };
    };
  };
}
```

Each attribute of `pods` is a v1 Pod named after its key. Ship all images in
the configuration and give each build a new reference, as `archive.imageTag`
does here. Reusing a tag leaves a running Pod on the old image. Set budgets
in `idr.kubelet.settings`.

Manifests are public, so mount each secret as a read-only file. Set `user` to
the numeric user of the container, including when the image chooses it.
Rotating the secret restarts only the Pods that mount it.

Here `hostNetwork` means a private namespace of this service, in which only
loopback works. The machine cannot reach the Pods either, unless a command
enters the namespace:

```console
nsenter --net=/run/idr-network/namespaces/cabinet-<role-id>/namespace curl -fsS http://127.0.0.1:8080/
crictl --runtime-endpoint=unix:///run/cabinet-<role-id>-runtime/containerd.sock ps
```

#### Monitoring

With [telemetry](../telemetry/README.md), an alert after local Pod preparation
reports runs that took over a minute or used over five CPU seconds. The
journal lists the Pods stopped, the reason and the time each took.

A deployment succeeds once kubelet runs, even if a container then fails to
start. For an application that serves Prometheus metrics on port 9090 in
the private namespace, declare its endpoint in the role.

```nix
# In the cabinet service
idr.telemetry.metrics.app = {
  format = "prometheus";
  tcp.port = 9090;
};
```

When [Alloy](../alloy/README.md#alerts) sends its own metrics and the
application's metrics to the same [Mimir tenant on the mesh](../mimir/README.md#rules-and-alerts),
`IdrAlloyTargetDown` reports five minutes of failed scrapes. It names the
machine, service and endpoint.

The output of the containers stays on the machine. Read it with `crictl logs`.

#### Data

Pods can use `emptyDir` for disposable data and a `hostPath` of type
`Directory` at `/var/lib/idr-local-data/cabinet-<role-id>` for data to keep. All
Pods of the service share this directory. IDR creates it for root only and
preserves it across reboots. For a process with another user, create a
subdirectory with that owner and mount it with `subPath`. The data exists only
on this machine, so back it up.

#### Updates

A deployment that changes the manifest, image or secret of a Pod stops this
Pod within its `terminationGracePeriodSeconds` and starts the new one only
after it has exited. Two copies never run at the same time, and the
application is down in between. The other Pods keep running. A rollback works
the same way. All containers of the Pod get their stop signal at once, and
`preStop` hooks are not supported.

Allow time in [`activationTimeout`](../../docs/deployment.md#connection-settings-and-timeouts)
for importing the images and for the longest grace period of the outgoing Pods.

Before removing the service or making a change that
[needs a drain](../containerd/README.md#changes-that-need-a-drain), deploy
`pods = {};`, which stops the Pods, and then the change. Or deploy the change
with `--boot` and reboot. This also applies to a rollback across such a change,
so deploy-rs cannot roll back the deployment that adds the service with its
Pods. The data stays on the machine.
