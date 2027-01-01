## Kubernetes on IDR

Start with machines on the same [mesh](../nix/mesh/README.md). Use
[roles](concepts.md#roles) for the control plane, cluster administration and
worker pool. Roles can share a machine. Use at least two workers if you want
Kubernetes to move applications during maintenance.

### Configure the cluster

1. Choose Pod and Service ranges outside the machine and mesh networks.
   Use the same ranges and primary address family throughout the cluster.
   Declare the [authorities](../nix/kubernetes-pki/README.md) and run step-ca
   for the certificates of all services.
2. Configure a dedicated persistent [etcd cluster](../nix/etcd/README.md)
   and the [control plane](../nix/kubernetes-control-plane/README.md).
   Add [worker enrollment](../nix/kubernetes-enrollment/README.md), the
   [drain controller](../nix/kubernetes-drain/README.md) and
   [bootstrap](../nix/kubernetes-bootstrap/README.md).
3. Configure the [worker pool](../nix/kubernetes-node/README.md) with the
   [API network](../nix/kubernetes-api-network/README.md) and
   [add-ons](../nix/kubernetes-addons/README.md) for Cilium and cluster DNS.

The examples declare these mesh IDs in the roles'
[metadata](mk-role.md#role-metadata), as `<role>.<attribute>` here, and use
these TCP ports. Both sides of a connection name the same field of one SOPS
file as their preshared key, which IDR
[generates](../nix/secrets/README.md#generate-a-sops-value). Allow incoming
connections on the service that receives them.

| Service | Mesh ID | Port | Clients |
| --- | --- | ---: | --- |
| etcd | `kube-etcd.etcdId` | 2379 | API servers |
| Kubernetes API | `control.apiId` | 6443 | Other control plane services, workers and cluster administration |
| step-ca | `control.caId` | 9000 | Services with a certificate of `idr.certificates` |
| API callback gateway | `workers.callbacksId` | 8131 | API servers |
| Kubelet | `workers.poolId` | 10250 | API servers |
| Registrar | `administration.regId` | 9443 | Workers |
| Drain controller | `administration.maintenanceId` | 9444 | Workers |
| Bootstrap | `administration.initializeId` | | |
| Application publisher | `administration.publishId` | | |

### Three servers

For service through the loss of any one server, put one mesh etcd member
and one Kubernetes etcd member on each of three independent machines.
Give each member its own persistent storage. Keep heavy builds and image imports
off the disks serving etcd. Even on separate filesystems, [disk
contention](https://etcd.io/docs/v3.7/tuning/#disk) can delay lease renewals
long enough for controllers to lose leadership.
Run the control plane, step-ca,
registrar, approver and cluster administration roles on all three.
Use the same declarations for the bootstrap and publisher replicas.
Use mesh discovery for the replicated services and run a worker and an
ingress gateway on each machine.
Give each server its own mesh login so you can
[withdraw a lost server's links](mesh-operations.md#withdraw-a-machines-registrations)
independently.

Spread CoreDNS, the Cilium operator and applications across machines.
A scheduling preference can put every replica on the first worker to
join. Kubernetes leaves them there when the others arrive. With one worker
per machine and one maintenance turn at a time, use the
[add-on spread constraints](../nix/kubernetes-addons/README.md#customize).
Apply the same rule to stateless Deployments, matching their own labels.
Keep room for the workload on two workers and allow one disruption in
each replicated workload's disruption budget. For traffic through Envoy,
allow time to [retry a failed connection](../nix/envoy/README.md#mesh-clusters)
before the client times out.

For a single writer, use leader election or a single replica with storage
that can move safely. Allow for the time to detect failure, fence the old
writer and start its replacement. Storage and the route to the gateways
must also tolerate losing a machine.

Use automatic enrollment, the [service certificate
issuer](../nix/kubernetes-pki/README.md#certificates-of-services) and the
default authority lifetimes. Workers and services renew their credentials
locally. For the mesh etcd members, use [local issuance](../nix/etcd/README.md#certificates-from-the-clusters-own-authority)
with `idr.etcd.ca` on trusted signing hosts. Otherwise include their
certificates in CI renewal and deployment. Schedule key rotation in CI.

### Start the cluster

Enable the roles before installing fresh machines. On running machines,
[deploy](deployment.md) the roles together, in any order. When the mesh
sees no ready member of a required peer before a switch, the switch starts
the dependent services in the background. The first machine can finish its
deployment while it still waits for an etcd quorum. Allow enough
[activation time](deployment.md#connection-settings-and-timeouts) for
bootstrap, enrollment and any application rollout you wait for.

The bootstrap services elect one writer through the mesh. It initializes
the enrollment registry once and records progress in Kubernetes.
After the deployments, check `kubectl get --raw=/readyz`, `kubectl get nodes`
and the [add-ons](../nix/kubernetes-addons/README.md#install). After a reboot,
Ready can still describe the previous boot. Check that each Node's
`status.nodeInfo.bootID` matches `/proc/sys/kernel/random/boot_id` on
its machine.

Check replica placement with `kubectl get pods -A -o wide`. Before directing
traffic to an application, reach its Service by DNS from a Pod and send a
request through each ingress gateway. Gateways can still be discovering
their backends when all Pods are Ready.

Back up Kubernetes etcd, the repository with its SOPS files and application
data. Rebuilding mesh coordination state alone leaves enrollment intact.

### Run applications

Use the [application publisher](../nix/kubernetes-state/README.md) for the
namespaces you manage from Nix. Leave other namespaces to their users.
[Preload images](../nix/containerd-images/README.md#preload-images-on-a-worker)
or give containerd access to a registry.

Use a ClusterIP Service for clients in the cluster. To use IDR gateways,
bind a ServiceAccount to a [mesh template](../nix/kubernetes-pod-mesh/README.md)
and offer it on the [workers](../nix/kubernetes-pod-mesh/worker/README.md).
Each bound Pod gets its own mesh address. Cilium policies govern the primary
Pod network. Mesh grants govern the additional WireGuard interface.

For [Ceph volumes](../nix/kubernetes-ceph-csi/README.md) and
[KubeVirt](../nix/kubevirt/README.md), add the worker modules and import
their modules in the bootstrap service. For privileged node agents,
enable `idr.kube-apiserver.flags.allow-privileged` on each API server and
limit writes to the agents' namespaces to trusted administrators.

Running Pods can survive a control plane outage. After a reboot, kubelet
needs the API to learn which Pods to run. Use
[local static Pods](../nix/kubelet/README.md#local-only-static-pods) for
workloads that must start offline.

### Grow the pool

Set `idr.mesh.instanceName.generate = true;` in the worker service. Deploy
the same configuration to fresh machines. Each worker keeps its generated
name across reboots. Never clone initialized worker storage. Fence and
[retire a worker](../nix/kubernetes-drain/README.md#retire-a-worker) before
releasing its address.
