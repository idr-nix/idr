## Kubernetes add-ons

The add-ons are the Cilium operator, CoreDNS and a DNS cache on each worker.
Declare them in the [bootstrap service](../kubernetes-bootstrap/README.md),
which installs the CRDs, grants and workloads. The other services take their
parts from there: [workers](../kubernetes-node/README.md) get the images and
the matching kubelet and [Cilium](../cilium/README.md) settings.

### Install

This example extends four services of the role `administration`, which the
machine `control` runs as in the
[bootstrap guide](../kubernetes-bootstrap/README.md#the-administration-role):
the bootstrap service `initialize`, the
[registrar](../kubernetes-enrollment/README.md) `reg`, the
[drain controller](../kubernetes-drain/README.md) `maintenance` and the
[publisher](../kubernetes-state/README.md#apply-from-a-machine) `publish`. It
also extends the worker `pool` of the role `workers`.

```nix
# In the initialize service, added to its imports
imports = [top.inputs.idr.modules.service.kubernetes-addons];
idr.kubernetes-addons = {
  dnsIPs = ["10.96.0.10" "fd44::a"];
  localDNSIPs = ["10.96.0.11" "fd44::b"];
};
```

```nix
# In the `let` of the administration role, with control as in the bootstrap guide
addons = control."initialize-${meta.id}".idr.kubernetes-addons;

# In the reg service, in place of its agentRole
idr.kubernetes-registrar.agentRole = addons.agentRole;

# In the maintenance service
idr.kubernetes-drain-controller.managedDaemonSets = addons.managedDaemonSets;

# In the publish service, in the imports of its idr.kubernetes-state
imports = [addons.state];
```

```nix
# In the `let` of the workers role, with control as in the worker guide
addons = control."initialize-${roles.administration.id}".idr.kubernetes-addons;

# In the pool service, added to its imports
imports = [addons.worker];
```

The module adds the add-ons to bootstrap's `infrastructure`, ahead of the rest.

`addons.state` adds to the publisher's
[state declaration](../kubernetes-state/README.md). It lets the Cilium agents
record the network identity of each Pod in the namespaces declared there.
Network policies need this to recognize Pods on other workers. For a declaration
that you [apply with a command](../kubernetes-state/README.md#apply-with-a-command),
add `addons.state` to its `imports`.

The operator and CoreDNS run on the Pod network. They need these settings on the
[control plane](../kubernetes-control-plane/README.md).

- The controller manager allocates a Pod range to each Node.
- Pods can reach the API servers at the addresses that they advertise. The
  [API network](../kubernetes-api-network/README.md) provides this.
- The API certificate covers the first address of the Service range and
  `kubernetes.default.svc`.

The objects live in the namespace `idr-addons`, or in the one that `namespace`
names. Keep it out of the [state declaration](../kubernetes-state/README.md)
and closed to application authors. If you change the registrar's
`agentNamespace`, set the same here.

For workers with preissued credentials, list the users of the Cilium agents'
certificates in `agentUsers`. Without a registrar, also set
`agentNamespace = null`. While moving from one to the other, keep both. Remove
the users once every worker has its new credentials.

Deploy all roles together, then check the result.

```sh
kubectl -n idr-addons rollout status deployment/cilium-operator
kubectl -n idr-addons rollout status deployment/coredns
kubectl -n idr-addons rollout status daemonset/node-local-dns
```

### DNS

`dnsIPs` are the addresses of CoreDNS and `localDNSIPs` those of the cache. Take
free addresses from the cluster's Service ranges, one per IP family, with the
primary family first. The defaults suit an IPv4 cluster with the range
`10.96.0.0/16`. Kubernetes does not change the address of a Service: choose
`dnsIPs` for good, and change `localDNSIPs` only by retiring the cache, as
below. `clusterDomain` is the cluster's DNS domain, `cluster.local` by default.

Pods ask the cache on their own worker, which asks CoreDNS. There is no fallback
to the cache of another worker. For workers with taints, add the matching
tolerations to the DaemonSet `node-local-dns` in [`patches`](#customize). With
`localDNSIPs = []` in a new cluster, Pods ask CoreDNS directly.

CoreDNS answers only for the cluster. Applications reach outside hosts through a
[forward proxy](../kubernetes-pod-mesh/README.md#https-inspection), which
resolves their names itself. If Pods have to resolve other names, list resolvers
in `upstreams` that the Pod network already reaches. By default, workers give
Pods no route to outside addresses.

To remove the cache, set `retireLocalDNS = true` and deploy. Bootstrap deletes
it, and CoreDNS answers at its addresses from then on, for the Pods and
[KubeVirt guests](../kubevirt/README.md#run-a-guest) that started with them.
New Pods ask CoreDNS directly. Before you retire the cache, a NetworkPolicy
that allows DNS only to the cache has to allow the CoreDNS Pods too. By
default they have the label `k8s-app: kube-dns`.

The addresses stay taken. To free them, wait until every worker has taken
that deployment, then restart every Pod and VirtualMachine that started on a
worker before it did. Then set `localDNSIPs = []`, remove
`retireLocalDNS` and deploy. After that the cache can return at other
addresses. If you remove only `retireLocalDNS`, the cache returns at its old
addresses, and Pods that use them have no DNS until the cache Pod on their worker
is Ready.

### Customize

`patches.<kind>.<name>` overrides fields of the objects. Attributes are merged
and lists are replaced. Keep the images, which the workers have preloaded.

```nix
# In the initialize service
idr.kubernetes-addons.patches.Deployment = let
  spread = matchLabels: [
    {
      topologyKey = "kubernetes.io/hostname";
      minDomains = 2;
      maxSkew = 1;
      nodeTaintsPolicy = "Honor";
      whenUnsatisfiable = "DoNotSchedule";
      labelSelector = {inherit matchLabels;};
      matchLabelKeys = ["pod-template-hash"];
    }
  ];
in {
  coredns.spec.template.spec.topologySpreadConstraints = spread {k8s-app = "kube-dns";};
  cilium-operator.spec.template.spec.topologySpreadConstraints = spread {name = "cilium-operator";};
};
```

With three workers on separate machines, this keeps the two CoreDNS replicas
apart and does the same for the Cilium operator. If only one eligible worker
has started, the second replica of each waits. Each rollout spreads its own
replicas.
The same rule lets three application replicas fit on two eligible workers
during a drain. Use it for stateless Deployments with one worker draining
at a time. IDR cannot verify a required topology spread for a joint drain,
a persistent volume move or a [single Pod replacement](../kubernetes-drain/README.md#replace-single-pods).

The add-ons run in
[user namespaces of their own](../kubernetes-bootstrap/README.md#isolating-pods).
For an override such as `hostNetwork = true`, the declaration adds the exception
that its account needs. Also set the label
`pod-security.kubernetes.io/enforce` to `"privileged"` in
`patches.Namespace.idr-addons`. On the host network, each replica of the operator
needs a worker of its own.

### Updates and maintenance

An update starts the new cache Pod on a worker before it stops the old one, so
leave room for a second one everywhere. After the new cache passes two readiness
probes, the old cache keeps answering for ten seconds while traffic switches.

The operator and CoreDNS run two replicas each, which prefer separate workers.
Both replicas can start on the first worker to join. When Kubernetes taints a
Node as unreachable or not ready, these Pods tolerate the taint for 30 seconds
before eviction. Reserve enough capacity for both on one worker during a drain,
and for a third CoreDNS Pod during an update.

A disruption budget keeps one of the two CoreDNS Pods serving during a drain.
With the cache or any other [node service](../kubernetes-drain/README.md#node-services),
the drain needs another worker for replacement Pods. On a single worker without
node services, set `replicas = 1` for CoreDNS in [`patches`](#customize) so the
budget allows the drain. DNS is then down until the worker returns.

Bootstrap deletes the objects that you remove from the declaration, apart from
the namespace and the CRDs, which stay with their data.

#### Retire a worker

A drain evicts the DNS cache with the worker's other Pods, since
`managedDaemonSets` lists it, and a
[retirement](../kubernetes-drain/README.md#retire-a-worker) keeps it off the
worker for good. A worker without a drain controller has to lose its Pods
before its retirement. Once its applications have left, withdraw the cache
there with a taint that it does not tolerate.

```sh
kubectl taint node "$node" example.org/retired=true:NoExecute
```
