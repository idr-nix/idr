## etcd gRPC proxy

`modules.service.etcd-proxy` runs etcd's gRPC proxy as a modular service in a
network namespace of its own. Only the namespaces that it links to can
connect. The proxy finds a working member and passes on each client's own
etcd login, so users and roles apply as without it.

### Reach a cluster in the mesh

Declare the etcd service by its mesh ID, which covers all its instances.
Applications on the machine then share one mesh workload. The roles declare
their services' mesh IDs in their
[metadata](../../../docs/mk-role.md#role-metadata).

```nix
# nix/role/app/flake-module.nix
idr.meta.roles.app.etcdAppClientId = "cccccccccccc";

# nix/role/app-store/flake-module.nix
idr.meta.roles.app-store.appStoreId = "aaaaaaaaaaaa";
```

```nix
# In the app role
system.services."etcd-app-client-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.etcd-proxy];
  idr.mesh.id = meta.etcdAppClientId;
  idr.etcd.proxy.endpoints.${top.self.idr.meta.roles.app-store.appStoreId}.psk = {
    sopsFile = ./etcd-client.enc.json;
    key = "psk";
    generate.wireguard.psk = true;
  };
  idr.network.links = let
    grpc = { proto = "tcp"; port = 2379; };
  in {
    "service-a-${meta.id}".inbound = { inherit grpc; };
    "service-b-${meta.id}".inbound = { inherit grpc; };
  };
};
```

The links name the [namespaces](../../network/README.md) of the applications,
here those of the role's mesh services `service-a` and `service-b`. Both
connect to `http://etcd-app-client-<role-id>.link.idr:2379`, each with its own
etcd user.

On the etcd [members](../README.md#mesh-members), import the module that the
proxy provides for them. It declares the proxy as a peer with the same PSK and
opens the client port to it.

```nix
# In the app-store service
imports = [
  top.inputs.idr.modules.service.etcd
  top.self.nixosConfigurations.beta.config.system.services."etcd-app-client-${top.self.idr.meta.roles.app.id}".idr.etcd.proxy.endpoints.${meta.appStoreId}.module
];
```

Set the endpoint's `port` if the members' `clientPort` is not 2379.

### Reach members on hosts

Give each member's `endpoint` for this machine's client group, by member name.
The proxy then runs outside the mesh and needs no `idr.mesh.id`.

```nix
# In the app role
system.services."etcd-main-${meta.id}" = let
  member = top.self.nixosConfigurations.alpha.config.system.services."store-${top.self.idr.meta.roles.store.id}".idr.etcd;
in {
  imports = [top.inputs.idr.modules.service.etcd-proxy];
  idr.etcd.proxy.endpoints.alpha = member.clients.beta.endpoint;
  idr.network.links."service-a-${meta.id}".inbound.grpc = { proto = "tcp"; port = 2379; };
};
```

List every member of the cluster, so that the proxy can use the others when
one is down. Use one proxy per cluster.

On a member's own machine, the same `endpoint` leads to it over a local link
instead of WireGuard. The other members stay reachable as usual. A member that
only its own machine uses needs no client group and no keys. Give the proxy its
`localEndpoint`.

```nix
# In the app role on the member's machine, in place of the service above
system.services."etcd-main-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.etcd-proxy];
  idr.etcd.proxy.endpoints.alpha = config.system.services."store-${top.self.idr.meta.roles.store.id}".idr.etcd.localEndpoint;
  idr.network.links."service-a-${meta.id}".inbound.grpc = { proto = "tcp"; port = 2379; };
};
```

### The mesh's own cluster

The [mesh](../../mesh/README.md) runs such a proxy itself for each cluster that
lists `endpoints`.

```nix
# Here member is the store service's idr.etcd on alpha, as above.
idr.mesh.etcd.main = {
  ipv6Prefix = "fd5a:1c3e:9b27";
  endpoints.alpha = member.clients.beta.endpoint;
  username = "mesh-${config.networking.hostName}";
  password = {
    sopsFile = ./mesh-etcd.enc.json;
    key = "password";
    generate.password = {};
    rotate = null;
  };
};
```

The machine that runs the member joins the mesh in the same way, with
`endpoints.alpha = config.system.services."store-${top.self.idr.meta.roles.store.id}".idr.etcd.clients.beta.endpoint`
or the member's `localEndpoint`.

The proxy `idr-etcd-mesh-main` and the mesh agent each run in a private
namespace, and only the agent can connect to the proxy. To move a machine from
the [local proxy](../README.md#local-proxy), replace `endpoint` with
`endpoints` in all its clusters in one deployment.
