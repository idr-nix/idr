## Kubernetes worker enrollment

With enrollment, a [worker](../kubernetes-node/README.md) pool grows by
starting more machines with the same configuration. The registrar gives each
new worker a permanent name, an address and its first credentials. The
approver then lets the cluster sign its certificates.

Every machine with the pool's configuration can add workers, with the etcd
password of that configuration and the PSKs of its peers, so give the worker
role only to trusted machines. If one is stolen, see
[A stolen machine](#a-stolen-machine). For workers with certificates that you
issue yourself, see the
[other methods](../kubernetes-pki/README.md#worker-certificates).

### Configure the cluster

The controller manager needs both
[worker signers](../kubernetes-pki/README.md#signing-and-approval). On the API
servers, grant TCP port 6443 to the mesh IDs of the registrar and the workers.
[step-ca](../kubernetes-pki/README.md#certificates-of-services) imports the
module of the service `reg` for the certificates that it asks for. The roles
declare the mesh IDs in their [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/administration/flake-module.nix
idr.meta.roles.administration.regId = "eeeeeeeeeeee";

# nix/role/control/flake-module.nix
idr.meta.roles.control.apiId = "aaaaaaaaaaaa";
idr.meta.roles.control.caId = "777777777777";

# nix/role/workers/flake-module.nix
idr.meta.roles.workers.poolId = "222222222222";
```

```nix
# In the administration role
top: {config, lib, ...}: let
  roles = top.self.idr.meta.roles;
  meta = roles.administration;
  cfg = config.idr.roles.${meta.name};
  registrarPsk = key: {sopsFile = ./registrar.enc.json; inherit key; generate.wireguard.psk = true;};
  root = top.config.idr.secrets."kube-${roles.kube-ca.id}".certificate.caBundle;
  inherit (config.system.services."reg-${meta.id}".idr.certificates.cluster) issue;
  api = client: {
    server = "https://${roles.control.apiId}.mesh:6443";
    caFile = root;
    inherit client;
  };
  reg = config.system.services."reg-${meta.id}".idr.kubernetes-registrar;
  approver = config.system.services."approve-${meta.id}".idr.kubelet-serving-approver;
in {
  # ... generated role declarations
  imports = [top.inputs.idr.modules.nixos.certificates];

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [reg.retirement];
    system.services = {
      "reg-${meta.id}" = {
        imports = with top.inputs.idr.modules.service; [kubernetes-registrar certificates];
        idr.certificates.cluster = {
          id = roles.control.caId;
          psk = registrarPsk "ca-peer";
          rootCertificate = root;
          issue = {
            https.domains = ["${meta.regId}.mesh"];
            registrar.client.commonName = "blue:registrar";
            approver.client.commonName = "blue:approver";
          };
        };
        idr.mesh = {
          id = meta.regId;
          peers.${roles.control.apiId}.psk = registrarPsk "api-peer";
          peers.${roles.workers.poolId} = {
            psk = {sopsFile = ./workers.enc.json; key = "registrar-peer"; generate.wireguard.psk = true;};
            inbound.enrollment = {proto = "tcp"; port = 9443;};
          };
        };
        idr.kubernetes-registrar = {
          cluster = "blue";
          api = api issue.registrar;
          username = "blue:registrar";
          serving = issue.https;
          workers.${roles.workers.poolId} = "mesh";
          ipv4Pool = "172.22.0.0/16";
          agentRole = "cilium";
        };
      };
      "approve-${meta.id}" = {
        imports = [top.inputs.idr.modules.service.kubelet-serving-approver];
        idr.network.join = "reg-${meta.id}";
        idr.kubelet-serving-approver = {
          inherit (reg) enrollment;
          users = ["blue:approver"];
          api = api issue.approver;
        };
      };
    };
  };
}
```

```nix
# In the initialize service of the same role, as in the bootstrap guide
idr.kubernetes-bootstrap = {
  enrollment = reg.bootstrap;
  grants = approver.resources;
};
```

Run as many replicas of both services as you need. They keep their state in
Kubernetes.

[Bootstrap](../kubernetes-bootstrap/README.md) creates the registry, the
namespace `idr-enrollment`, once per cluster and installs the grants and the
policies that keep the registry from deletion and refuse
[revoked](#a-stolen-machine) workers. If you install them with your own tool,
the package `reg.bootstrap` has the objects under `enrollment/`. Create those in
`new/` a single time and apply `grants.json` and `admission.json` on every
change.

Choose these settings for the life of the cluster:

- `cluster` is the cluster's name in all its services.
- `ipv4Pool` is a private range for this cluster's workers alone. It needs an
  address for every worker that you have not retired. A new pool applies to
  new workers only, so keep the old range reserved.
- For IPv6 only, omit `ipv4Pool` and disable IPv4 in the workers' Cilium
  settings. Pods then reach neither the API nor webhooks: the
  [API network](../kubernetes-api-network/README.md) needs IPv4 on the workers
  and an IPv4 first Service range. For a pool on a
  [private IPv4 network](../kubernetes-node/README.md#private-ipv4-network),
  set `workers.<id> = "physical"`. Those workers use the address of their
  interface.
- `agentRole` is the ClusterRole of the [Cilium agents](../cilium/README.md).
  The [add-ons](../kubernetes-addons/README.md) install it as `cilium`.

Only administrators and these services may write to the namespaces
`idr-enrollment`, `idr-node-bootstrap` and `idr-node-agents`. Whoever can
create a token or a Pod in the last two gets the access of a worker or its
agent.

### Add a worker pool

The [worker example](../kubernetes-node/README.md#configure-a-pool) is the other
side. It imports `kubernetes-enrollment`, names the cluster and the registrar, and
generates the worker's name.

To grow the pool, deploy the role to another machine with empty storage. It
generates a name `<name>.<id>.mesh`, with the pool's mesh ID, enrolls and
registers its Node. No change to the registrar or to other machines is needed. Set
`instanceName = "east"` instead to choose the name of a single worker.

Credentials renew in the background while the registrar and the API are
reachable. The worker renews its one-hour tokens after about 40 minutes.
With [telemetry](../telemetry/README.md), it alerts when renewal of the tokens
or its HTTPS certificate is two minutes overdue. That leaves about 18 minutes
to restore service before the Cilium agent loses API access.

### Keep a worker's identity

A worker's name, key and address belong to its storage. The default machine
preserves that storage across reboots, together with the kubelet's and
containerd's. To put it on another disk, set
[`idr.dataDirs`](../systemd/README.md#data-directories-of-modular-services)
on the worker and its child services.

- **Reboot.** The worker returns under its name with its saved credentials,
  also while the registrar and the API are down. It needs the registrar only
  if its mesh address changed.
- **Move.** Stop the old machine for good and move all of the worker's
  storage.
- **Copy.** Never start a second machine from the storage of an enrolled
  worker, including from an image or a snapshot.
- **Loss.** A worker without its storage cannot return under its old name.
  Start a new one and [retire](#retirement) the old name.
- **Deleted Node.** Never delete the Node of a worker that you want to keep. The
  worker cannot register again under its name. Treat it as lost: stop it, start a
  new one on empty storage and retire the old name. If its kubelet has registered
  a Node again, delete that one too.

An absent worker keeps its name and address until you retire it.

### Renew an enrolled worker

A worker's credentials renew by themselves, also those of a replaced authority. To
replace its tokens and HTTPS certificate at once, reload its enrollment service. The
unit is named after the worker service, here `pool`.

```sh
systemctl reload pool-<role-id>-enrollment.service
```

The old certificate stays in use until the new one is ready. The kubelet renews
its client certificate itself. After a
[replacement of their authority for a leak](../kubernetes-pki/README.md#after-a-leak),
the worker replaces both by itself.

### Change the agent grant

To change what Cilium agents may do, edit their ClusterRole. To give them another
role, install it with bootstrap and set `agentRole` of the registrar in the same
deployment. Bootstrap replaces the binding. Existing workers renew under the
role that bootstrap has installed, whichever service you deploy first. While
the binding itself is absent, the agents briefly lose its access and renewals
retry. New workers wait for both deployments.

If you install the grants with your own tool, delete the binding
`idr:idr-node-agents` right before you apply them, because Kubernetes cannot point
an existing binding at another role.

### Retirement

List the workers to retire in `retired` of the registrar. The
[worker role](../kubernetes-node/README.md#configure-a-pool) takes this list,
so deploy the registrar and the pool together. Each machine then
[retires](../kubernetes-drain/README.md#retire-a-worker) its own worker among
them.

```nix
# In the reg service
idr.kubernetes-registrar.retired = [
  "x7k2.${top.self.idr.meta.roles.workers.poolId}.mesh"
];
```

The registrar retires a listed worker once no kubelet runs it: when the Lease
of its Node has not been renewed for the Lease's duration since the drain
controller retired the worker, or for an hour otherwise. It then deletes the
Node and the worker's service accounts. A name can stay in the list.

For a lost machine, the example also provides
`idr-retire-reg-<role-id> /path/to/admin.kubeconfig x7k2.<id>.mesh`, which takes
the Node name. Run it where that kubeconfig reaches the API. It checks the same
Lease and registry, using your own API access. You can repeat it after an
interruption. Use the list for a running machine so that the worker drains first.

Retirement frees the address for another worker. The name and key stay
reserved forever, and a replacement enrolls as a new worker. Certificates of
the old worker stay valid until they expire, so make sure that neither the
machine nor a copy of its storage can start again.

### A stolen machine

Make these changes in one deployment of all machines, in any order. Keep the
deployment short. The API rejects the kubelet of a worker between the
deployment of the API servers and its own.

- Put the pool's mesh ID in the registrar's `closedPools`. This stops new
  enrollments even from mesh instances registered before the theft. Workers
  already bound to their Nodes can renew.
- List the machine's worker in `revoked` of the registrar, by its Node name. The
  registrar retires it at once, even while it runs, and the API refuses its Node
  and its certificate requests from then on. Keep the name in the list. Check with
  `kubectl get nodes` that its Node is gone. With telemetry, a revocation still
  pending after two minutes raises an alert. If the Node has no worker record,
  check who owns it before deleting it yourself.
- [Withdraw the pool configuration's mesh registrations](../../docs/mesh-operations.md#withdraw-a-machines-registrations).
  Rotate the password and raise the registration epoch together.
- [Replace](../kubernetes-pki/README.md#after-a-leak)
  `kube-node-client-<role-id>` with `idr-update-certs --force`, so that its
  kubelet certificate stops working. The other workers enroll again by
  themselves.

```nix
# In the reg service
idr.kubernetes-registrar = {
  closedPools = [roles.workers.poolId];
  revoked = ["x7k2.${roles.workers.poolId}.mesh"];
};
```

Check for workers the thief already enrolled, including those with a bootstrap
token but no Node yet. Check again when the deployment finishes. Add any
unknown names to `revoked` too.

```sh
kubectl get nodes
kubectl -n idr-enrollment get cm -o json |
  jq -r '.items[].data["worker.json"] // empty | fromjson | select(.state != "retired") | .nodeName'
```

A certificate that the machine got from the new authority before its worker was
revoked stays valid until it expires. It cannot bring back the Node, and it reads
no Secrets once Kubernetes has removed the Node's Pods.

With registration proofs, reopen the pool once the trusted machines have
registered on the new epoch and the unknown workers are revoked. No reboot
or editing of mesh etcd is needed.

For a legacy mesh without proofs, leave the pool closed and grow under a
new mesh ID with its own PSKs. No etcd
command or reboot is needed to stop enrollment. The machine's mesh peers,
including the API servers and the other workers, still keep their links to it.
To end those links or reopen the old pool, first do the following.

1. As etcd's root user, find the registrations of the pool that belong to none of
   your machines, and remove them. The `instanceName` in a registration is the
   first part of the Node name. One on a long etcd lease does not end by itself.
   `fd5a:1c3e:9b27` is the mesh's `ipv6Prefix` and `<id>` the pool's mesh ID.

   ```sh
   export ETCDCTL_ENDPOINTS=https://etcd-alpha.example.com:2379 ETCDCTL_USER=root
   etcdctl get --prefix /idr/mesh/fd5a:1c3e:9b27/services/<id>/instances/
   etcdctl del /idr/mesh/fd5a:1c3e:9b27/services/<id>/instances/<instance>
   ```

2. Reboot the machine's peers to forget the removed instances. Reopen the pool
   only once every registrar machine has rebooted.

### Restore the registry

The registry exists only in the cluster's database. Nix cannot rebuild it.
Keep it out of manifests, pruning and manual edits, and
[back up etcd](../kubernetes-control-plane/README.md#back-up-and-restore).
An admission policy refuses to delete it, to administrators too. Only when you
take down the cluster, delete the binding `idr-worker-registry-idr-enrollment`
first.

If the registry is lost or damaged, stop the registrar and bootstrap on all
machines and restore the whole database from one snapshot. Recreated objects
do not work, because the records refer to the identities of the original
ones. Before you start the API servers again, fence the workers that joined
after the snapshot. Their saved identity no longer matches the registry.
Replace them with machines on empty storage. The registrar retires the workers
of its lists again.

### Use enrollment without the worker module

The worker module passes the credentials to the kubelet, Cilium and the drain
controller. A worker service of your own can import `kubernetes-enrollment`
too. Run its `prepare` command as root before the kubelet and publish the
output at `identityFile`. Give `bootstrapToken` and `serving` to the kubelet,
and the bundle of the authorities that sign `serving` as `servingIssuers`.
Start Cilium with `agentToken` once the `agentReady` command succeeds. For
a physical network, append `--physical-ip` and the address to `prepare`. Keep
`/var/lib/idr-kubernetes-node/<unit>` with the worker's data and set
`idr.network.restartOnAddressChange = true`.
