## Kubernetes API network

The [API servers](../kubernetes-control-plane/README.md) run on the mesh and
Pods run in the cluster's own network. The API network connects them.
Pods reach the API through the Service `kubernetes.default`, and API servers
reach webhooks and aggregated APIs that run behind Services. TLS stays end
to end.

The first Service range must be IPv4. The workers need
[Cilium](../cilium/README.md) with kube-proxy replacement, the default of the
[worker module](../kubernetes-node/README.md).

### Connect the roles

Declare the network in the service of the API servers. The workers' service
imports its parts from there. The roles declare the mesh IDs in their
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/control/flake-module.nix
idr.meta.roles.control.apiId = "aaaaaaaaaaaa";

# nix/role/workers/flake-module.nix
idr.meta.roles.workers.poolId = "222222222222";
idr.meta.roles.workers.callbacksId = "cccccccccccc";
```

```nix
# In the api service of the control role. Here roles is top.self.idr.meta.roles.
imports = [top.inputs.idr.modules.service.kubernetes-api-network];
idr.kubernetes-api-network = {
  advertisements = "10.200.0.0/24";
  ingressConnections = 1024;
  egress = {
    id = roles.workers.callbacksId;
    port = 8131;
    psk = {sopsFile = ./api-egress.enc.json; key = "psk"; generate.wireguard.psk = true;};
  };
  kubelets.${roles.workers.poolId} = 10250;
  podCIDRs = ["10.61.0.0/16" "fd63::/96"];
  ports = [443];
  webhookURLs."admission.example.org:443" = {id = roles.egress.egressId; port = 8443;};
};
idr.mesh.peers.${roles.egress.egressId}.psk = {
  sopsFile = ./api-webhook.enc.json;
  key = "psk";
  generate.wireguard.psk = true;
};
```

```nix
# In the `let` of the workers role
net = top.self.nixosConfigurations.control.config.system.services."api-${roles.control.id}".idr.kubernetes-api-network;

# In its pool service, added to its imports
imports = [net.worker net.gateway];
```

`advertisements` is a private IPv4 range for the `advertiseAddress` of every
API server. Workers send connections to any address in it to a ready API
server over the mesh, so no interface needs to have them, and API servers
come and go without a change to the workers. Keep the range apart from all
other ranges, including the machines' `idr.network.addressing.ipv4Prefix`
(`10.203.0.0/16` by default). Without IPv6, leave its ranges out of
`podCIDRs`.

Import `net.worker` on every worker. Grant the workers port 6443 on the API's
mesh service, and grant the API their kubelet port, as in the
[worker example](../kubernetes-node/README.md#configure-a-pool). List each
pool's mesh ID and kubelet port in `kubelets`.

`ingressConnections` limits simultaneous connections from a worker's Pods to
the API. On a private network, the socket proxy allows 1,024 more by default
so kubelet and Cilium can still connect.

On a worker with the
[private IPv4 network](../kubernetes-node/README.md#private-ipv4-network),
add `net.physicalInputRules` to the machine's firewall. It lets local Pods
reach the API port through the advertised range.

```nix
# In the workers role, with net as above
{
  idr.network.physical.extraInputRules = net.physicalInputRules;
}
```

If workers reach the API through a TCP gateway, set `ingress` to the gateway's
mesh ID and port. Make the gateway a mesh peer of the workers.

### Webhooks and aggregated APIs

Import `net.gateway` on the workers that carry the API servers' calls into
the cluster, on at least two machines. They form a mesh service of their own
with the ID in `egress`, whose peers are the API servers. The PSK stays in
the control role's file, and these workers' machines become its recipients.
`kubectl logs` and `exec` do not depend on it.

`ports` lists the Service ports that API servers may call, which can differ
from the Pods' ports. Register in-cluster webhooks and aggregated APIs with
a Service reference. The Services need Pods as their backends.

For a webhook with a `url`, map its host and port in `webhookURLs` to an
API server mesh peer. For example, `https://admission.example.org/validate`
goes to port 8443 of the named gateway. Allow that port from the API peer
on the gateway. Forward TCP to the webhook, whose certificate must cover
`admission.example.org`. Kubernetes checks it with the webhook's `caBundle`.
When this map is set, the control plane egress selector accepts only the
listed destinations. Omit the map and peer if you use only Services.

The ports are open for every Service. Let only administrators change
webhooks, APIServices and the Services and EndpointSlices behind them. An
aggregated API also needs the
[front proxy certificate](../kubernetes-control-plane/README.md#webhooks-and-aggregated-apis).

After a boot, or a change that replaces Cilium's datapath, a gateway opens
once the worker's Cilium agent is ready. The mesh takes it out of use when its
proxy stops. To detect a worker that later loses its route to Services, also
probe a Service that you keep running for this purpose. Here it has the fixed
`clusterIP` `10.96.0.42` and answers plain HTTP on port 443. The probe checks
routing alone, so it needs no certificate.

```nix
# In the pool service
services.callbacks.idr.mesh.healthChecks.routing.exec = [
  "${pkgs.curl}/bin/curl" "--fail" "--silent" "--show-error"
  "--proxytunnel" "--proxy" "http://[::1]:8131"
  "http://10.96.0.42:443/ready"
];
```

All gateways count as unavailable until the probed Service runs. Make sure
that its Pods can start without a webhook.

### Metrics

On a machine with a [telemetry collector](../telemetry/README.md), the proxies
serve metrics on the loopback port `metricsPort`, by default 9902. Alerts report an unreachable API or gateway, failing callbacks,
slow connections and repeated refusals at the Pods' connection limit or for
undeclared targets. On a worker with the private IPv4 network, slow connections
to the API do not show, because its proxy connects to a local socket.
