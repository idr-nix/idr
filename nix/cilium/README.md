## Cilium agent

The Cilium agent connects the Pods of one Node and routes their traffic to
Services. A [Kubernetes worker](../kubernetes-node/README.md) runs and
configures its own agent. Import `modules.service.cilium-agent` yourself only
to [combine it with another runtime or kubelet](#use-your-own-runtime).

The agent runs as root of the machine. It needs a
[network namespace](../network/README.md) and a
[slice](../systemd/README.md#service-slices) of its own, which it shares with
the kubelet and the runtime of the Node. Any other process on the machine that
uses ClusterIPs must join both. On one machine, give Nodes with the same API
URL distinct names, even if separate meshes resolve that URL differently.

### Settings

`settings` takes the agent's options by their
[upstream names](https://docs.cilium.io/en/stable/cmdref/cilium-agent/)
without the leading `--`, with one value per option. A secret supplies a file
path.

```nix
# In the pool service of the workers role
services.cilium.idr.cilium = {
  settings.enable-l7-proxy = true;
  metricsPort = 9962;
};
```

`chainedPlugins` runs further CNI plugins after Cilium for every Pod. Add
their directories to `extraBinDirs`.

L7 network policies need `enable-l7-proxy`, as in this example. This option and
`enable-ipsec` work only in a private network namespace, such as that of a
worker on the mesh.

On a machine with a [telemetry collector](../telemetry/README.md), the agent
serves metrics on loopback. Alerts cover failing tasks, slow or failing Pod
network updates and nearly full maps. Use `metricsPort` to change the port.
Setting `settings.prometheus-serve-addr` yourself replaces the listener and
leaves collection and alerts to you.

### Service exposure and host networks

NodePorts listen only on loopback by default. Use an
[ingress gateway](../../docs/kubernetes.md#run-applications) for HTTP and
other TCP traffic. A NodePort can serve clients on a private network where
no gateway carries their protocol, for example routers sending NetFlow
datagrams over UDP.

Choose worker addresses that only the intended clients can reach. Cilium
forwards connections to Pods before the machine's and the mesh's firewall
rules apply. Every NodePort Service can use these addresses.

On workers in the machine's physical namespace, the default NodePort range
(`30000`–`32767`) overlaps the [mesh](../mesh/README.md) ports. Set one
range for the cluster on the API servers, and let the workers read it from
there.

```nix
# In the api service of the control role
idr.kube-apiserver.flags.service-node-port-range = "28000-29999";

# In the pool service of the workers role, with control as in the worker guide
services.cilium.idr.cilium.settings = {
  nodeport-addresses = "192.168.10.0/24";
  node-port-range = lib.replaceStrings ["-"] [","] control."api-${roles.control.id}".idr.kube-apiserver.flags.service-node-port-range;
};
```

Health checks for external load balancers are off. With
`enable-health-check-nodeport = true` they listen on all addresses of the
worker, whatever `nodeport-addresses` says, so restrict them in the firewall.

Outside a private namespace, with `idr.network.placement` set to `"physical"`
or `"root"`, the agent shares the network with the rest of the machine:

- Only one agent can run there, and the interfaces in `devices` should carry
  no other traffic control or XDP programs.
- Set `net.ipv4.conf.all.rp_filter` to 0 on the machine.
- Cilium leaves the machine's iptables rules, masquerading and routes alone.
  `kube-proxy-replacement` needs `install-iptables-rules = true` and a list
  of interfaces in `devices`. Include a public interface only to publish
  Services on it.

### Use your own runtime

This example connects an existing [kubelet](../kubelet/README.md#use-your-own-runtime),
`east-kubelet`, and [containerd](../containerd/README.md#serve-kubernetes-clients), `east-runtime`.
The namespace of the mesh workload `east` has a private interface and a route
to the API that works before Pods have a network.

```nix
# In the machine configuration
{
  idr.network.interfaces.fabric = {
    namespace = "east-${top.self.idr.meta.roles.workers.id}";
    match.macAddress = "02:00:00:00:00:02";
    addresses = ["172.22.0.2/24"];
  };
  # Pod traffic from the other workers
  idr.network.namespaces."east-${top.self.idr.meta.roles.workers.id}".firewall.uplinkInput = ''
    iifname "fabric" ip saddr { 172.22.0.3, 172.22.0.4 } udp dport 8472 accept
  '';
}
```

```nix
# In the workers role
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.workers;
  cfg = config.idr.roles.${meta.name};
  inherit (config.system.services."east-agent-${meta.id}".idr.cilium) cni;
  worker = {
    idr.network.join = "east-${meta.id}";
    idr.slice = {enable = true; name = "east\\x2d${meta.id}";};
  };
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services = {
      "east-agent-${meta.id}" = {
        imports = [worker top.inputs.idr.modules.service.cilium-agent];
        idr.cilium = {
          nodeName = "east.${meta.eastId}.mesh";
          api = {
            server = "https://10.203.0.1:6443";
            tlsServerName = "api.example.org";
            caFile = ./api-ca.pem;
            client = {
              cert = {sopsFile = ./east-agent.enc.json; key = "cert";};
              certKey = {sopsFile = ./east-agent.enc.json; key = "key";};
            };
          };
          settings = {
            enable-ipv6 = false;
            ipv4-node = "172.22.0.2";
            k8s-require-ipv4-pod-cidr = true;
            devices = "fabric";
            direct-routing-device = "fabric";
            routing-mode = "tunnel";
            tunnel-protocol = "vxlan";
            kube-proxy-replacement = true;
            enable-bpf-masquerade = true;
          };
          # Succeeds once the Node is closed and its Pods are gone
          drainCheck = ["${pkgs.coreutils}/bin/test" "-f" "/run/east-${meta.id}/drained"];
        };
      };
      "east-runtime-${meta.id}" = {
        # ... its containerd settings. With the kubelet's mounts, write
        # idr.sharedMounts = kl.runtimeMounts // {${cni.sharedMount}.target = "/run/cilium";};
        imports = [worker];
        idr.sharedMounts.${cni.sharedMount}.target = "/run/cilium";
        idr.containerd.settings.plugins."io.containerd.cri.v1.runtime".cni = {
          bin_dirs = cni.binDirs;
          conf_dir = cni.confDir;
        };
      };
      "east-kubelet-${meta.id}" = {
        # ... its kubelet settings
        imports = [worker];
      };
    };
  };
}
```

Use the kubelet's Node name and addresses. The kubelet has to start first: the
agent waits until the Node reports these addresses. Give each agent a
credential of its own with the permissions of the [cluster's agent
role](#cluster-resources).

In place of a certificate, `api.tokenFile` takes a ServiceAccount token from
a runtime file, alone in a directory that only root can read. Replace it by
renaming at least a minute before it expires. The agent picks it up without a
restart.

If the Node name and addresses are known only at startup, set `identityFile`
to the [same file as the kubelet's](../kubelet/README.md#name-and-addresses-from-a-file)
in place of `nodeName`, `ipv4-node` and `ipv6-node`. Start the agent after the
service that writes it, and restart it when an address changes. For a new Node
name, write a file at a new path and set `identityFile` to it in the
[drained switch](#maintenance).

#### Dual stack over the mesh

Agents can also tunnel IPv4 and IPv6 Pod traffic over the IPv6 [mesh](../mesh/README.md).
Join the agent, kubelet and runtime to a mesh workload and declare the workers
as peers of one another. Assign each Node a PodCIDR per family and an IPv4
address that is unique in the cluster.

```nix
# In the workers role
system.services = {
  # The mesh workload of the Node
  "west-${meta.id}" = {config, ...}: {
    # ... mesh ID and peers
    idr.mesh.firewall.input = ''
      iifname "idr-mesh" ip6 saddr ${top.idr-lib.meshRange config.idr.mesh} udp dport 8472 accept
    '';
  };
  "west-agent-${meta.id}" = {
    # ... as the agent above, in the network of west
    idr.cilium.settings = {
      devices = "idr-mesh";
      direct-routing-device = "idr-mesh";
      routing-mode = "tunnel";
      tunnel-protocol = "vxlan";
      underlay-protocol = "ipv6";
      k8s-require-ipv4-pod-cidr = true;
      k8s-require-ipv6-pod-cidr = true;
      kube-proxy-replacement = true;
      enable-bpf-masquerade = true;
    };
  };
};
```

Use this firewall rule in place of an `inbound` port, which does not cover all
tunnel packets. Add a rule for each further mesh ID that has workers.

#### A runtime in its own user namespace

Such a runtime cannot change the Node's network. Its CNI requests go through a
broker on the machine, which runs Cilium's plugin for it. Workers with
[isolation](../kubernetes-node/README.md#isolation) do this themselves. For
your own runtime, enable the broker on the agent:

```nix
# In the east-agent service
idr.cilium.broker = {
  enable = true;
  registration = "/run/east-worker-${meta.id}/worker.json";
};

# In the workers role. Starts containerd in a user namespace of its own.
systemd.services."east-worker-${meta.id}" = let
  inherit (config.system.services."east-agent-${meta.id}".idr.cilium) broker;
in {
  requires = [broker.worker.unit];
  after = [broker.worker.unit];
  # ...
};
```

The service `east-worker-<role-id>` has to:

1. Enter the Node's network namespace before it creates the user namespace.
2. Bind `broker.worker.source` read-only at `broker.worker.target` in the
   runtime's mount namespace, in place of the shared mount. Keep it out of Pods.
3. Configure containerd with `cni.binDirs` and `cni.confDir` as above.
4. Write the registration as root of the machine, and replace it by renaming:

```json
{
  "version": 1,
  "generation": "5f0c2a9e1b7d4c3a",
  "isolation": "userNamespace",
  "namespaces": {"user": "/run/east-worker-<role-id>/user", "net": "/run/netns/idr-mesh-east-<role-id>"},
  "ids": {"root": {"uid": 524288, "gid": 524288}}
}
```

`namespaces` are paths where the namespaces stay mounted. Choose a new random
`generation` each time you create the user namespace, after all processes of
the previous one have ended. The broker then removes their network
attachments.

Chained plugins run inside the runtime's user namespace and can change only
the Pod's network. For `hostPort`, use `kube-proxy-replacement` in place of
the `portmap` plugin.

### Cluster resources

The [add-ons](../kubernetes-addons/README.md) install the CRDs, the agent's
ClusterRole and the Cilium operator for a cluster. To install them yourself:

- Apply the CRDs from the agent's `idr.cilium.crds` before it starts. They
  match its package.
- Grant the agents the ClusterRole of the same Cilium release.
- Allocate PodCIDRs to Nodes in the controller manager.
- Run one operator of the same release with `skip-crd-creation=true`. Turn off
  `set-cilium-node-taints`, `remove-cilium-node-taints` and
  `set-cilium-is-up-condition`, which expect the agents to be Pods.

### Maintenance

In IDR's development shell, `idr-update-packages cilium` updates the agent,
the CRDs and the operator together. It takes the latest patch of the current
minor release before moving to the next minor. When you update your project's
IDR input, deploy the workers and add-ons together in any order. The agents
can all restart at once. New Pods wait for their worker's agent.

Pods keep their network and addresses while the agent restarts. Run the command in
`cni.healthCheck` as root to check the agent, and request a ClusterIP from the
Node's namespace and slice to check Services.

Drain the Node before you change its name, API address, slice, network
namespace, address families or routing. Workers do this themselves. With your
own runtime, close the Node to new Pods, drain it with the agent and runtime
running, and then switch. `drainCheck` must succeed from before the switch
until it ends. With IPsec or IPIP, deploy such a change with `--boot` and
reboot: a live switch cannot remove their kernel state.

To remove a Node, drain it in the same way and remove its services together in
a live switch. With IPsec or IPIP, also remove its network namespace in this
switch. Then delete the Node object.
