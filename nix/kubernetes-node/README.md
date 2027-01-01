## Kubernetes worker

Import `modules.service.kubernetes-node` once per worker. It runs
[containerd](../containerd/README.md) with its
[images](../containerd-images/README.md), [kubelet](../kubelet/README.md) and
the [Cilium agent](../cilium/README.md) as nested services. They share one
network namespace and one slice.

The cluster needs a reachable [API](../kubernetes-control-plane/README.md),
a [registrar](../kubernetes-enrollment/README.md) and a
[drain controller](../kubernetes-drain/README.md). The
[overview](../../docs/kubernetes.md) shows how the roles fit together.

### Configure a pool

Enable this role on every machine of the pool. Each machine generates its
own worker name at the first start, so the same configuration can run on any
number of VMs with fresh disks. The machines share one mesh account, so leave
its [signed access](../mesh/README.md#signed-access) unset: that is for one
machine each. The role declares the pool's mesh ID in its
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/workers/flake-module.nix
idr.meta.roles.workers.poolId = "222222222222";
```

```nix
# In the workers role
top: {config, lib, pkgs, ...}: let
  roles = top.self.idr.meta.roles;
  meta = roles.workers;
  cfg = config.idr.roles.${meta.name};
  # The authority of every server and client in the cluster
  root = top.config.idr.secrets."kube-${roles.kube-ca.id}".certificate.caBundle;
  control = top.self.nixosConfigurations.control.config.system.services;
  registrar = control."reg-${roles.administration.id}".idr.kubernetes-registrar;
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    idr.kubernetes-drain.retire."pool-${meta.id}" = registrar.retired;
    system.services."pool-${meta.id}" = {config, ...}: {
      imports = with top.inputs.idr.modules.service; [
        kubernetes-node
        kubernetes-enrollment
        # The PSKs that the API servers, the registrar and the drain
        # controller have for the pool
        control."api-${roles.control.id}".idr.mesh.peers.${meta.poolId}.module
        control."reg-${roles.administration.id}".idr.mesh.peers.${meta.poolId}.module
        control."maintenance-${roles.administration.id}".idr.mesh.peers.${meta.poolId}.module
      ];
      idr.mesh = {
        id = meta.poolId;
        instanceName.generate = true;
        peers = {
          # The API servers also connect to the kubelets
          ${roles.control.apiId}.inbound.kubelet = {proto = "tcp"; port = 10250;};
          # Other workers of the pool
          ${meta.poolId}.psk = {sopsFile = ./pool.enc.json; key = "psk"; generate.wireguard.psk = true;};
        };
      };
      idr.kubernetes-node = {
        api = {server = "https://${roles.control.apiId}.mesh:6443"; caFile = root;};
        clientCAFile = root;
        issuers = {
          client = top.config.idr.secrets."kube-node-client-${roles.control.id}".certificate.caBundle;
          serving = top.config.idr.secrets."kube-node-serving-${roles.control.id}".certificate.caBundle;
        };
        transport.mesh.pools = [config.idr.mesh.id];
        enrollmentTimeout = 720; # Longer than the first cluster bootstrap
        serviceProbe = [
          (pkgs.writers.writeNu "probe-worker-service" ''
            let result = ^${pkgs.curl}/bin/curl --max-time 3 -sS -o /dev/null --cacert ${root} https://10.96.0.1/version | complete
            if $result.exit_code in [7 28 35] { exit 75 }
            exit $result.exit_code
          '')
        ];
      };
      idr.kubernetes-enrollment = {
        cluster = "blue";
        registrar = {server = "https://${roles.administration.regId}.mesh:9443"; caFile = root;};
      };
      idr.kubernetes-drain.controller = {
        host = "${roles.administration.maintenanceId}.mesh";
        port = 9444;
        caFile = root;
      };
      services.kubelet.idr.kubelet.settings.systemReserved = {cpu = "500m"; memory = "1Gi";};
    };
  };
}
```

`issuers` are the [node authorities](../kubernetes-pki/README.md#signing-and-approval).
A worker enrolls again by itself when its certificates have an authority that
they no longer contain.

The machine `control` runs the registrar `reg`. Each machine of the pool takes
the registrar's list of workers to [retire](../kubernetes-enrollment/README.md#retirement)
and retires its own among them. If a machine takes lists from several
clusters, keep Node names unique across them. Retirement matches by name
alone, even across meshes.

The API servers, the registrar and the drain controller each declare the
pool as their peer with a PSK of their own, which the pool imports, and open
TCP 6443, 9443 and 9444 to it.
Configure the API servers' [access to kubelets](../kubernetes-pki/README.md#api-server-access-to-kubelets).
Also import the worker parts of the [API network](../kubernetes-api-network/README.md),
which connects Pods to the API, and of the [add-ons](../kubernetes-addons/README.md),
which supply cluster DNS and the Cilium operator.

`serviceProbe` requests a ClusterIP from the worker's network. After
maintenance the worker returns to service only when it succeeds. The example
probes the Service `kubernetes` through the API network. It shows that Services
work, whatever the API answers. If you probe an application instead, choose one
that stays available while this worker drains. Exit with 75 while the Service is
still starting. The example includes curl's status 35, as the API network closes
connections while it reaches no API server. Other failures are errors.

#### Worker names

The worker's Node is called `<instance name>.<mesh ID>.mesh`, for example
`east.222222222222.mesh`. To choose the name yourself, set
`instanceName = "east";` in place of `instanceName.generate`, with a
different name on each machine. See
[named instances](../mesh/README.md#named-instances).

Containerd uses the Node name as its hostname, so a Pod on the host network
sees it as well. The machine keeps its own hostname, which can be the same on
all VMs of the pool.

#### First start

See [start the cluster](../../docs/kubernetes.md#start-the-cluster) for a new
cluster. A deployment waits up to `idr.kubernetes-node.enrollmentTimeout`
seconds, 210 by default, for enrollment and as long again for the first Cilium
credential. Then it fails, and the worker keeps retrying. If you deploy the worker
together with a new cluster, set the option above the timeout of the
[cluster bootstrap](../kubernetes-bootstrap/README.md), as in the example. Allow
for both waits in your deployment tool.

A new Node accepts Pods as soon as Kubernetes reports it Ready. In an
established cluster, set `idr.kubernetes-node.probeOnJoin = true;` to wait for
`serviceProbe` too. Until then the Node has the taint
`idr.io/worker-starting:NoSchedule`. Allow only trusted workloads to tolerate
it. If the probe requests an application, the first worker needs a backend that
tolerates the taint or runs outside the cluster.

### Pod traffic and gateways

The mesh peers above serve the worker itself. Cilium carries the traffic
between Pods in VXLAN tunnels, over the mesh or a
[private network](#private-ipv4-network), and applies Kubernetes network
policies to it. Connect applications to the outside world through
[gateways](../../docs/kubernetes.md#run-applications).

`transport.mesh.pools` opens Cilium's tunnel port to the listed mesh peers.
The example allows the pool's own workers. For traffic between pools, declare
each as a peer of the other and add its ID to the other's list. Keep the same
tunnel protocol and port across the pools.

A Pod can also have its own [mesh address](../kubernetes-pod-mesh/README.md)
and peers. Mesh grants control that traffic, independently of network policies.

Image pulls are blocked by default. Preload images with
`services.containerd.idr.containerd.images."k8s.io"` or give containerd
[access to a registry](../containerd-images/README.md#pull-images-from-a-registry).

Choose disjoint ranges for worker addresses, Pods and Services. The registrar
assigns each worker an IPv4 address from its `ipv4Pool` in addition to the mesh
IPv6 address. Keep IPv4: the [API network](../kubernetes-api-network/README.md),
through which Pods reach the API and webhooks, needs it on the workers and an
IPv4 first Service range.

#### Private IPv4 network

Workers can exchange Pod traffic directly over a trusted private network.
These tunnels have no encryption or authentication. The whole worker runs
in the machine's physical network namespace. A Pod on the host network can
therefore reach the uplinks without a gateway. Only use this mode where you
can trust those Pods and every machine on the private network.

The API, registrar and drain controller stay on the mesh. In the role above,
replace `transport.mesh` and omit the worker peer:

```nix
# In the pool service
idr.kubernetes-node.transport.physical.interface = "fabric";
services.cilium.idr.cilium.settings.install-iptables-rules = true;
```

Declare the pool as `"physical"` on the registrar and use IPv4-only Pod and
Service ranges. The interface needs one stable IPv4 address in the machine's
physical namespace. Only one Cilium agent can use that namespace, so a machine
can have one such worker.

```nix
# In the machine configuration
{
  boot.kernel.sysctl."net.ipv4.conf.all.rp_filter" = 0;
  idr.network.physical = {
    enable = true;
    extraInputRules = ''
      iifname "fabric" ip saddr 192.168.10.0/24 udp dport 8472 accept
    '';
    # The cluster's Pod range
    extraForwardRules = ''
      iifname { "lxc*", "cilium_*" } ip daddr 10.61.0.0/16 accept
    '';
  };
}
```

### Isolation

By default, kubelet, containerd and the Pods run in a user namespace of the
worker. Root in the worker is an unprivileged user on the machine. The Cilium
agent runs on the machine itself. Each ordinary Pod gets
[another user namespace](../kubernetes-bootstrap/README.md#isolating-pods)
inside the worker. All workers on a machine still share its kernel, so run
tenants that do not trust each other on separate machines.

After setup, kubelet and the optional Nix snapshotter cannot create or join
namespaces or change their user or group IDs. Kubelet can mount Pod volumes.
The snapshotter can manage the ownership and removal of image layers.
Programs they start directly, such as image credential providers, inherit
these restrictions and cannot gain privileges through setuid executables.
Containerd starts Pods separately with their own security contexts.

An isolated kubelet gets Pod and container statistics from containerd by
default (`PodAndContainerStatsFromCRI`). Its `/metrics/cadvisor` endpoint
reports the runtime's metrics. Leave this enabled on shared machines so
kubelet can start while another worker has private cgroups.

On the host, `systemctl show -P MainPID pool-<role-id>-kubelet` and
`systemctl show -P MainPID pool-<role-id>-containerd` give the host PIDs of the
daemons. For a worker with shared images, use
`pool-<role-id>-containerd-nix-snapshotter` for its snapshotter. Replace
`pool-<role-id>` with the worker service name.

In this mode, Pods on the host network cannot bind ports below 1024, open raw
sockets or change the worker's network. For a workload that needs this, or
[raw block volumes](../kubernetes-ceph-csi/README.md#raw-block-volumes), use a
separate pool with `idr.kubernetes-node.isolation = "host";`. Kubelet and
containerd then run as root of the machine. Ordinary Pods keep their own user
namespaces. Changing the mode drains the worker and empties its image store.

To give kubelet and Pods a host path in an isolated worker, list it in
`idr.kubernetes-node.binds`. A Pod with a `hostPath` volume there also has to
share the worker's users, so list its account as an
[exception](../kubernetes-bootstrap/README.md#exceptions).

#### User ID reservations

Each worker reserves host user and group IDs for itself and for
`idr.kubernetes-node.podSlots` Pods, 1024 by default. The kubelet's `maxPods`
cannot exceed this number. The default ID range has room for 27 such workers
on a machine. Set a lower `podSlots` to run more, or change
`idr.kubernetes-node.ids.ranges` on the machine. For a NixOS container on the
same machine, set `privateUsers` to a number. Workers leave its IDs out,
along with fixed IDs of NixOS users and groups.

Changing `podSlots` drains the worker. IDR checks that the new reservations
fit before moving Pods and checks again at the switch.
Lowering `podSlots` keeps the IDs reserved, so
set a small value before the first start. In host mode, growth needs free IDs
immediately after the reservation. A reservation also stays after you
remove the worker from the configuration. If it is the machine's last worker,
set `idr.kubernetes-node.ids.keepRegistry = true;` on the machine in the same
change. This keeps the retirement command and monitoring available.

To release the IDs, [retire the worker](#remove-a-worker), remove it from the
configuration and erase its local data, including logs. The command lists the
paths to check, including earlier locations. Give `--absent` once for each
missing or empty directory whose data you have erased.

```console
idr-kubernetes-ids status
idr-kubernetes-ids retire pool-<role-id>
idr-kubernetes-ids retire pool-<role-id> --absent /persist/var/lib/idr-kubelet/pool-<role-id>-kubelet --confirm
```

An unmounted disk can look like a missing or empty directory. Remove empty
directories that still belong to the worker. Check any other bind sources and
revoke access to external volumes and snapshots that use the same IDs before
you confirm. Once the last reservation is gone, you can remove `keepRegistry`.

### Storage

Keep the worker's name with its data.

| Content | Location for `pool` |
| --- | --- |
| Generated name | `/var/lib/idr-mesh-names/pool-<role-id>.json` |
| Enrollment | `/var/lib/idr-kubernetes-node/pool-<role-id>` |
| Kubelet and local Pod data | `/var/lib/idr-kubelet/pool-<role-id>-kubelet` |
| Containerd | `/var/lib/pool-<role-id>-containerd` |
| User IDs of all workers on the machine | `/var/lib/idr-kubernetes-ids` |

IDR preserves them across reboots. To place them on another filesystem, set
[`idr.dataDirs.default`](../systemd/README.md#data-directories-of-modular-services)
on the worker, which then also holds the name, and on its `services.kubelet`
and `services.containerd`.

Kubelet measures free space on the whole filesystem holding containerd.
When sharing it with other workers or the Nix store, leave room for their
data and for pinned images. If these alone exceed `imageGCLowThresholdPercent`,
deleting every unused image still cannot reach the cleanup target.

Keep the mesh ID and the service name stable. To move a worker, fence the old
machine and move the listed files and directories to a machine with no worker
reservations. Take only this worker's name file from `idr-mesh-names`. If you
set `idr.mesh.instanceName.path`, take that file instead. Never clone the
storage of a started worker. A copy would use the same name and key.

After a reboot the worker needs the mesh to confirm its address and the API to
learn its Pods. For an application that must start without either, use
[local-only static Pods](../kubelet/README.md#local-only-static-pods).

### Maintenance

Use an ordinary live switch for upgrades. New versions of kubelet, containerd
and Cilium restart in place and Pods keep running. Changes to storage, the
slice, the network or isolation, and another minor version of Kubernetes,
drain the worker first. The
[drain controller](../kubernetes-drain/README.md#deploy-to-a-worker) takes one
worker at a time, respects disruption budgets and waits for capacity elsewhere.

The deployment waits for the drain and for the worker to return, each up to
`idr.kubernetes-drain.rolling.timeoutSeconds`, 480 by default. If the drain
does not finish, the switch fails before it stops the worker.

With `deploy --boot`, a change takes effect at the next boot. A shutdown
[drains](../kubernetes-drain/README.md#deploy-to-a-worker) the worker in its
turn too. It waits up to `rolling.shutdownWaitSeconds` for the turn, then up
to `rolling.timeoutSeconds` for the drain. The first limit defaults to the
second. A worker stops without a drain if either limit expires or the
controller cannot say who holds the turn for a minute. The worker returns
after the boot once its `serviceProbe` succeeds.

Deploy a new minor version of Kubernetes to the workers and the control plane
in any order. The deployment does not wait: a worker keeps its old kubelet,
with all of its settings, until every API server that the API URL's name
resolves to in mesh DNS runs the new version. The workers then drain in turns
and start the new kubelet. If it does not get ready, the worker returns with
the old one and tries again later. `idr-kubernetes-drain status` on the machine
shows the state of the change. With [telemetry](../telemetry/README.md), one
that waits for over a day raises an alert.

After a boot, a worker also starts its old kubelet while an API server is still
older than the new one. A worker without an old one, such as a new machine, runs
no Pods until every API server answers and runs kubelet's minor version or one
of the next three. Meanwhile, the other workers of its cluster can take the
drain turn. If the worker drained at its shutdown, deployments to it go ahead.
Otherwise, those that need its drain fail while it waits. With telemetry, a
worker that waits for over an hour raises an alert.

Without a drain controller, a live switch starts the new kubelet at once.
Deploy a new minor version to such a worker with `--boot` and reboot it.

To change `maxPods` or resource reservations without holding up a deployment,
put them in a bundle:

```nix
# In the pool service
idr.kubernetes-drain.rolling = {
  wait = 30;
  bundle = pkgs.writeTextDir "budget/worker.conf" (builtins.toJSON {
    apiVersion = "kubelet.config.k8s.io/v1beta1";
    kind = "KubeletConfiguration";
    maxPods = 64;
  });
};
```

The switch then gives the worker 30 seconds to get its turn before queuing
the new bundle. Set `wait = 0` to queue immediately, or `wait = null` to
require the turn during deployment. Adding or removing the bundle itself drains the worker once. It
retries a queued change, and with
[telemetry](../telemetry/README.md) it alerts when a bundle stays pending.
Other changes that need a drain require a positive wait or `null`.

#### Several workers on one machine

Each worker gets a slice of its own from its service name. Limit each slice,
for example with `idr.slice.settings.MemoryMax = "45%";` on the worker, and its
kubelet [offers](../kubelet/README.md#resources) only that. Without limits,
reserve what the other workers need. For one change that affects several
workers at once, see
[several workers on one machine](../kubernetes-drain/README.md#several-workers-on-one-machine).

#### Remove a worker

A worker that is switched off keeps its name and address and can return at any
time. To remove one permanently, start its replacement first, then
[retire it](../kubernetes-drain/README.md#retire-a-worker).

### Preissued credentials

A worker can also run without a registrar, with a fixed name and certificates
that you [declare](../kubernetes-pki/README.md#preissued-certificates) for it.
Omit the `kubernetes-enrollment` import, its settings and the registrar's list
from the role above, and add:

```nix
# In the `let` of the workers role
certificate = name: top.config.idr.secrets."${name}-${roles.kube-ca.id}".certificate;

# In the pool service, with instanceName in place of its instanceName.generate
idr.mesh.instanceName = "east";
idr.kubernetes-node.transport.mesh.ipv4 = "172.22.0.2";
services.kubelet.idr.kubelet.credentials = {
  mode = "preissued";
  api.client = certificate "kube-east";
  serving = certificate "kube-east-serving";
};
services.cilium.idr.cilium.api.client = certificate "kube-east-agent";
idr.kubernetes-drain.rolling.enable = false;
```

Give each worker a different `ipv4`. Omit it on a private network.

A [declared worker](../kubernetes-pki/README.md#signing-and-approval) uses the
same role without `mode`, with its bootstrap certificate as `api.client`. On a
private network, omit `serving` too.

With `rolling.enable = false`, a switch that needs a drain is refused. Drain
such a worker by hand, or supply
[drain credentials](../kubernetes-drain/README.md) for it.
