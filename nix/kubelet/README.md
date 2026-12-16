## Kubelet

Import `modules.service.kubelet` to
[combine it with your runtime and CNI](#use-your-own-runtime).

For an application that has to start on one machine without a cluster, use
[local-only static Pods](#local-only-static-pods).

### Settings

`settings` takes the fields of the upstream
[KubeletConfiguration](https://kubernetes.io/docs/reference/config-api/kubelet-config.v1beta1/),
including `featureGates`. `flags` takes command-line options without the
leading `--`:

```nix
# In the worker role
system.services.pool.services.kubelet.idr.kubelet = {
  settings = {
    maxPods = 80;
    failSwapOn = false;
    systemReserved = {cpu = "500m"; memory = "1Gi";};
  };
  flags.node-labels = "example.org/site=east";
};
```

Kubelet writes its settings to the journal, so keep secrets out of them.

#### Resources

Each kubelet offers the capacity of the whole machine to its cluster, whatever
the limits of its slice. Subtract what other services and workers on the
machine need with `systemReserved` and `kubeReserved`, and check
the allocatable resources of the Node after a deployment.

Kubelet refuses to start on a machine with active swap, which the default
[disk layout](../../docs/mk-machine.md) has. With `failSwapOn = false` it
starts, and Pods run without swap by default.

If the slice restricts devices, allow `/dev/kmsg r` and, for statistics on
ZFS, `/dev/zfs rw`. For device plugins, also match the devices that a plugin
advertises to the worker's [PCI assignments](../pci/README.md).

#### CPU and memory managers

With `cpuManagerPolicy = "static"`, reserve CPUs for the system with
`reservedSystemCPUs` or a CPU quantity in `settings`. With
`memoryManagerPolicy = "Static"`, distribute the reserved memory over the NUMA
nodes in `reservedMemory`. Its sum must equal the memory in `systemReserved`
and `kubeReserved` plus the hard eviction threshold.

Kubelet stores the resulting assignments and does not start with a
policy that contradicts them. To change the policy, its options or these
reservations, also when rolling back:

1. Drain the worker, stop kubelet and check that the runtime has no Pods left.
2. Delete the affected file in kubelet's `root` directory, for example
   `/var/lib/idr-kubelet/pool-kubelet/root`: `cpu_manager_state` for CPU
   changes, `memory_manager_state` for memory changes. With a
   [data directory](../systemd/README.md#data-directories-of-modular-services),
   `root` is in its `data` subdirectory.
3. Switch to the new configuration.

Keep both files in all other cases.

### Use your own runtime

A kubelet needs a CRI v1 runtime with systemd cgroups, a CNI and a network
namespace. In this example the mesh workload `east` provides the network and
`east-runtime` is an existing [containerd service](../containerd/README.md#serve-kubernetes-clients).
The parent role assigns the node address, configures the CNI and grants the
kubelet access to the API.

```nix
top: {config, ...}: let
  rt = config.system.services.east-runtime;
  kl = config.system.services.east-kubelet.idr.kubelet;
  runtime = "${rt.systemd.unitName}.service";
  placement = {
    idr.network.join = config.system.services.east.systemd.unitName;
    idr.slice = {enable = true; name = "east";};
  };
  leaf = sopsFile: {
    cert = {inherit sopsFile; key = "cert";};
    certKey = {inherit sopsFile; key = "key";};
  };
in {
  system.services = {
    east-runtime = {
      imports = [placement];
      idr.sharedMounts = kl.runtimeMounts;
      idr.drain.triggers = kl.drainTriggers;
    };
    east-kubelet = {
      imports = [placement top.inputs.idr.modules.service.kubelet];
      systemd.service = {wants = [runtime]; after = [runtime];};
      idr.kubelet = {
        nodeName = "east.222222222222.mesh";
        nodeIPs = ["172.22.0.2"];
        credentials = {
          api = {
            server = "https://aaaaaaaaaaaa.mesh:6443";
            caFile = ./api-ca.pem;
            client = leaf ./east-bootstrap.enc.json;
          };
          clientCAFile = ./kubelet-callers.pem;
          serving = leaf ./east-serving.enc.json;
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
}
```

Both services must share the network namespace and the slice. The runtime
needs `runtimeMounts` to see Pod volumes, and `drainTriggers` so that a switch
does not change the kubelet's identity or policies under running Pods. Each
worker on a machine needs its own runtime, slice and Node name.

`enableServer` opens TCP 10250 for logs and exec. Grant it to the API servers
and configure their access to kubelets.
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
{"version":1,"nodeName":"east.222222222222.mesh","nodeIPs":["172.22.0.2","fd31:1::2"]}
```

The name must be a mesh instance name. Kubelet reads the file at each start,
so restart it when an address changes. The Node name must stay the same as long
as kubelet keeps its state.

#### Credentials

Kubelet uses separate keys as a client of the API and for its own HTTPS
server. The API needs Node authorization, RBAC and NodeRestriction.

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

Without `serving`, kubelet requests a certificate from the cluster. Approve
these requests only after checking the requester and every requested address.
For a serving certificate from SOPS, keep `sops.keepGenerations = 1` to let
kubelet reload it in place. If you retain old generations, IDR restarts kubelet
when the certificate or key changes.

#### Budgets from a file

A parent can supply `systemReserved`, `kubeReserved`, `maxPods` and
`podPidsLimit` at runtime. Point
`flags.config-dir` to a root-owned directory with KubeletConfiguration files
named `*.conf`. Restart kubelet after changing them.

```nix
{pkgs, ...}: {
  system.services.east-kubelet.idr.kubelet = {
    flags.config-dir = "/run/east/budget";
    budgetSource = pkgs.writeTextDir "worker.conf" (builtins.toJSON {
      apiVersion = "kubelet.config.k8s.io/v1beta1";
      kind = "KubeletConfiguration";
      systemReserved = {cpu = "500m"; memory = "2Gi";};
    });
    requiredReservations = ["cpu" "memory"];
  };
}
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
top: {pkgs, ...}: let
  archive = pkgs.dockerTools.buildImage {
    name = "idr.invalid/cabinet";
    config.Entrypoint = [
      "${pkgs.busybox}/bin/busybox" "httpd" "-f"
      "-p" "127.0.0.1:8080" "-h" "${pkgs.writeTextDir "index.html" "ready"}"
    ];
  };
  image = "${archive.imageName}:${archive.imageTag}";
in {
  system.services.cabinet = {
    imports = [top.inputs.idr.modules.service.local-pods];
    idr.local-pods = {
      images.${image} = archive;
      pods.status.spec = {
        hostNetwork = true;
        dnsPolicy = "Default";
        containers = [{
          name = "web";
          inherit image;
          imagePullPolicy = "Never";
          securityContext = {
            runAsUser = 65532;
            allowPrivilegeEscalation = false;
            capabilities.drop = ["ALL"];
          };
        }];
      };
    };
  };
}
```

Each attribute of `pods` is a v1 Pod named after its key. Ship all images in
the configuration and keep the previous version declared for a rollback.
Manifests are public, so keep secrets out of them. Set budgets in
`idr.kubelet.settings`.

Here `hostNetwork` means a private namespace of this service, in which only
loopback works. The machine cannot reach the Pods either, unless a command
enters the namespace:

```console
nsenter --net=/run/idr-network/namespaces/cabinet/namespace curl -fsS http://127.0.0.1:8080/
crictl --runtime-endpoint=unix:///run/cabinet-runtime/containerd.sock ps
```

#### Data

Pods can use `emptyDir` for disposable data and a `hostPath` of type
`Directory` at `/var/lib/idr-local-data/cabinet` for data to keep. All Pods of
the service share this directory. IDR creates it for root only and preserves it
across reboots. For a process with another user, create a subdirectory with
that owner and mount it with `subPath`. The data exists only on this machine,
so back it up.

#### Updates

A changed manifest or image replaces the Pod at the next switch. The new Pod
can start while the old one is still running. If two copies must never write
to the data at the same time, use the following steps for **every** change of
the manifest, including a rollback. Also use them before changing the runtime
or removing the service. Turn off your deployment tool's automatic rollback
for this time.

1. Deploy `pods = {};` and keep the images. Wait until both commands succeed
   without output:

   ```console
   crictl --runtime-endpoint=unix:///run/cabinet-runtime/containerd.sock pods -q
   ctr -a /run/cabinet-runtime/containerd.sock -n k8s.io tasks ls -q
   ```

2. Keep the service from starting again, also after a reboot. Leave
   `cabinet-runtime.service` running.

   ```console
   touch /var/lib/idr-local-maintenance/cabinet/closed
   systemctl stop cabinet.service
   ```

3. Deploy the new configuration. To remove the service, deploy without it and
   stop here. Its data and the `closed` file stay.
4. Check that the commands from step 1 still print nothing, then start the
   service:

   ```console
   rm /var/lib/idr-local-maintenance/cabinet/closed
   systemctl start cabinet.service
   ```
