## Kubernetes Pods on the mesh

Pods can be instances of a [mesh](../mesh/README.md) service. Each Pod gets
its own WireGuard interface, mesh address and name next to its ordinary Pod
network. Gateways for [SIP](../sip/README.md), [TURN](../coturn/README.md) and
[HTTP](../envoy/README.md) reach it like any other workload. The application
needs no sidecar, mesh key or etcd access.

A template describes the mesh service. A binding gives it to the Pods of one
Kubernetes ServiceAccount.

### Declare a service

A controller approves the cluster's bindings. Its service, here in the
administration role, also declares the templates and bindings. This declaration
connects Pods to a SIP gateway and gives them a TURN password. The roles
declare the mesh IDs in their [metadata](../../docs/mk-role.md#role-metadata).
The roles of the workers and the gateway declare the secrets that their
machines read, as
[secrets of the project](../secrets/README.md#generate-a-sops-value).

```nix
# nix/role/workers/flake-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.workers;
in {
  # ... generated metadata and module
  idr.meta.roles.workers.voiceId = "111111111111";
  idr.secrets = {
    "carrier-psk-${meta.id}" = {sopsFile = ./carrier-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
    "turn-${meta.id}" = {sopsFile = ./turn.enc.json; key = "current";};
  };
}
```

```nix
# nix/role/carrier/flake-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.carrier;
in {
  # ... generated metadata and module
  idr.meta.roles.carrier.carrierId = "999999999999";
  idr.secrets."trunk-${meta.id}" = {sopsFile = ./trunk.enc.json; key = "password";};
}
```

```nix
# nix/role/administration/flake-module.nix
idr.meta.roles.administration.podMeshId = "333333333333";
```

```nix
# In the administration role
top: {config, lib, ...}: let
  roles = top.self.idr.meta.roles;
  meta = roles.administration;
  cfg = config.idr.roles.${meta.name};
  s = top.config.idr.secrets;
  root = s."kube-${roles.kube-ca.id}".certificate.caBundle;
in {
  # ... generated role declarations
  imports = [top.inputs.idr.modules.nixos.certificates];

  config = lib.mkIf cfg.enable {
    system.services."pod-mesh-${meta.id}" = {config, ...}: {
      imports = with top.inputs.idr.modules.service; [kubernetes-pod-mesh certificates];
      idr.certificates.cluster = {
        id = roles.control.caId;
        psk = {sopsFile = ./ca-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        rootCertificate = root;
        issue.pod-mesh.client.commonName = config.idr.kubernetes-pod-mesh.declaration.controllerUser;
      };
      idr.mesh = {
        id = meta.podMeshId;
        peers.${roles.control.apiId}.psk = {sopsFile = ./api-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      };
      idr.kubernetes-pod-mesh.api = {
        server = "https://${roles.control.apiId}.mesh:6443";
        caFile = root;
        client = config.idr.certificates.cluster.issue.pod-mesh;
      };

      idr.kubernetes-pod-mesh.declaration = {
        # Kubernetes usernames of these components
        installer = "blue:bootstrap";
        controllerUser = "blue:pod-mesh";
        maintenance = ["blue:drain"];

        templates.voice = {
          declaration = {
            imports = [top.inputs.idr.modules.service.sip];
            idr.mesh.id = roles.workers.voiceId;
            idr.sip = {
              transport = "tcp";
              mediaPorts = {from = 10000; to = 10100;};
              gateways.carrier = {
                id = roles.carrier.carrierId;
                psk = s."carrier-psk-${roles.workers.id}";
                trunks.office = {
                  host = "sip.carrier.example";
                  numbers = ["+4930123456"];
                  authentication = {
                    username = "office";
                    password = s."trunk-${roles.carrier.id}";
                  };
                };
              };
            };
          };
          credentials.turn = {
            source = s."turn-${roles.workers.id}";
            onChange = "reload";
            reload.check = ["/bin/voice" "check-turn" "/run/turn/turn"];
          };
        };

        bindings.voice = {
          template = "voice";
          namespace = "calls";
          serviceAccount = "voice";
          containers = ["voice"];
          credentials.turn = {
            containers = ["voice"];
            mountPath = "/run/turn";
          };
          writers.users = ["blue:publisher"];
        };
      };
    };
  };
}
```

A template's `declaration` takes the options of an ordinary mesh service.
Without a gateway module, import `top.inputs.idr.modules.service.mesh` and set
the peers and their `inbound` ports.

The workers role holds what the workers read, the PSK and the TURN password.
The gateway reads the PSK too, so keep it in a file of its own: a reader can
decrypt the whole [SOPS file](../secrets/README.md#secrets-in-module-options).
The carrier role holds the trunk password, which only the gateway reads. The
controller's machines read none of these files.

[step-ca](../kubernetes-pki/README.md#certificates-of-services) imports the
module of the service `pod-mesh`, whose certificate names `controllerUser`.
Grant its mesh ID the API port on the API servers. If
[Kubernetes state](../kubernetes-state/README.md) manages the application's
namespace, add `controllerUser` to that namespace's `writers`.

### Connect the cluster

The other services take their parts from the controller. Here the
administration role also defines [bootstrap](../kubernetes-bootstrap/README.md)
as `initialize` and the [drain controller](../kubernetes-drain/README.md) as
`maintenance`.

```nix
# In the `let` of the administration role
mesh = config.system.services."pod-mesh-${meta.id}".idr.kubernetes-pod-mesh.declaration;

# In its initialize service, combined with its other settings
idr.kubernetes-bootstrap = {
  inherit (mesh) infrastructure inventories;
  isolation = {inherit (mesh) requesters;};
};

# In its maintenance service, combined with its other settings
idr.kubernetes-drain-controller = {
  inherit (mesh) capabilities ephemeralDrivers;
};
```

Combine these lists with those of your other components.

The workers role defines the [workers](worker/README.md) as `pool`. It and the
carrier role read the declaration from the machine `control`, which runs the
administration role.

```nix
# In the `let` of the workers and carrier roles.
# Here roles is top.self.idr.meta.roles.
mesh = top.self.nixosConfigurations.control.config.system.services."pod-mesh-${roles.administration.id}".idr.kubernetes-pod-mesh.declaration;

# In the pool service, added to its imports
imports = [mesh.workerModule];

# In the carrier role, the SIP gateway
system.services."carrier-${meta.id}" = {
  imports = [mesh.templates.voice.service.idr.sip.gateways.carrier.module];
  idr.mesh.id = meta.carrierId;
};
```

The controller can run on several machines, one of which is active at a time.
Approved bindings keep working while it is down. After a change to the
declaration or its secrets, deploy the machines of the controller, the workers
and the gateways together, in any order. Protect the controller's certificate
like a cluster-wide maintenance credential. It can read Pods and request their
eviction in every namespace, including Pods without a binding. It cannot read
Secrets or cancel another controller's replacement requests.

### Deploy the application

Create the ServiceAccount with the application and select it in the workload.

```nix
{
  apiVersion = "apps/v1";
  kind = "Deployment";
  metadata = {name = "voice"; namespace = "calls";};
  spec = {
    replicas = 2;
    selector.matchLabels.app = "voice";
    template = {
      metadata.labels.app = "voice";
      spec = {
        serviceAccountName = "voice";
        containers = [{
          name = "voice";
          image = "registry.example/voice:v1";
          readinessProbe.tcpSocket.port = 5060;
          securityContext.capabilities.drop = ["ALL"];
        }];
      };
    };
  };
}
```

The mesh uses IPv6, so the application has to listen on IPv6. The container
reads the Pod's mesh address from `/run/idr-mesh/address` and the password
from `/run/turn/turn`. `sip.carrier.example` [resolves](worker/README.md#names)
to the gateway. Peers find a replica by its Pod name, such as
`voice-0.<id>.mesh` in a StatefulSet, with the mesh ID of the template.

Containers start once the Pod is registered on the mesh. Gateways send it new
work while its containers are ready. Set `required = false` in the template if
the application can start and serve without the mesh.

New Pods wait until the controller approves the binding and a worker
implements the template. `kubectl describe podmeshbinding calls.voice` shows
the approval, unfinished changes and their reasons. The Pod's condition
`idr.io/pod-mesh` shows its state on the mesh.

### Control access

A Kubernetes NetworkPolicy controls the ordinary Pod network. The template's
peers and `firewall` control the mesh. A declared gateway reaches the Pod even
if a NetworkPolicy denies all traffic.

`writers` limits who may deploy with the ServiceAccount and so run containers
under the service's mesh identity. Without it, the namespace's RBAC decides.
Workloads that already use the account keep creating Pods, so review them
first. If an operator creates the Pods, add its username to `controllers`.
Whoever may create that operator's objects can then run Pods under the
service's mesh identity.
RBAC alone decides who may use `kubectl exec` and `kubectl debug`, which give
access to the Pod's mesh network.

Bound Pods cannot use host namespaces, host paths, privileged containers or
capabilities that administer the network or kernel. Their containers also
lose `NET_RAW`, which bypasses the mesh firewall of the whole Pod. To let a
diagnostic container request it, name the container in the binding's
`rawNetworkContainers`.

#### Several namespaces

A template serves one namespace. Set `shared = true` to bind it in several.
Instance names then start with the namespace and end in a hash. Choose this
before the first use, since changing it renames the instances and replaces the
Pods.

If another tool manages the namespace, set the binding's `namespaceUID` to the
output of `kubectl get namespace calls -o jsonpath={.metadata.uid}`.

#### Bindings made in Kubernetes

To let administrators of a namespace bind their own ServiceAccounts, list the
namespace in the template's `imperative.namespaces` and the credentials they
may use in `imperative.credentials`.

```yaml
apiVersion: idr.io/v1
kind: PodMeshBinding
metadata:
  name: shop.web # <namespace>.<ServiceAccount>
spec:
  namespace: shop
  namespaceUID: <namespace UID>
  serviceAccountName: web
  template: web
  containers: [web]
```

Grant them `get`, `create`, `patch` and `delete` on `podmeshbindings.idr.io` in
a ClusterRole, and the verb `bind` on the same resource in a Role of their
namespace.

### Credentials

Workers write each credential to a file below `mountPath`, named after the
credential. Only the listed containers see it. A change replaces the file, so
the application has to open it again by path. `onChange` selects what else
happens in running Pods.

| `onChange` | Effect |
|---|---|
| `"none"` (default) | Nothing. The application notices the new file by itself. |
| `"reload"` | The containers receive a signal, by default `SIGHUP`. |
| `"replace"` | Pods are replaced one at a time. |

A [rotation of machine keys](../../docs/key-rotation.md) encrypts the values
anew, so the next deployment also reloads or replaces the Pods.

`reload.check` runs in the container until it exits with 0, for up to 60
seconds by default. Use a command that proves that the application accepted the
credential. Without a check, a delivered signal counts as success.

A reload that fails while a deployment waits for it fails that deployment. The
binding's status and an alert show a later failure. The Pod keeps serving unless
you set `reload.onFailure = "unready"`, which stops new work from the mesh until
the check succeeds. A failed check is repeated every minute.

For a credential held in a Kubernetes Secret, replace `source` with
`secret = {name = "voice"; key = "turn";}` and omit `mountPath` from the
binding. Mount the whole Secret as a volume in the Pod, without `subPath`.
For a file already on the worker, set `source.path` and a public
`generation` in the credential. Change the generation with the file.

#### Rotate a shared secret in one deployment

With a server that accepts the next value of a generated secret in advance,
as [coturn](../coturn/README.md#rotate-a-rest-secret) does, the server's role
declares the secret with its generator, and the Pods read it from the
server's configuration.

```nix
# In the declaration, with the gateway of the coturn guide on turn-1
templates.voice.credentials.turn.source =
  top.self.nixosConfigurations.turn-1.config.system.services."turn-${roles.turn.id}".idr.secrets.rest;
```

Deploy this once before the first rotation.
[`idr-rotate-keys --generated`](../../docs/key-rotation.md#generated-secrets)
then replaces the secret when it is due. Deploy the servers and the workers
after it, in any order within a day. The servers accept the previous value
for as long as credentials made with it last. After a leak of the file,
replace the current and the prepared value at once with `--force`.

#### Reload one Pod at a time

By default, updates and reloads proceed one Pod at a time across all
workers. Set `reload.coordinated = false` for independent reloads on each
worker. With coordination, the first failure pauses the rotation. The remaining Pods keep
the previous credential, and new Pods start with the new one. The server has to
accept [both values](#rotate-a-shared-secret-in-one-deployment) until the
rotation finishes. With a Kubernetes Secret, only the signals and checks take
turns, since Kubernetes updates the files itself.

Any of these resumes a paused rotation.

- Fix the cause while the failed Pod runs, so that its check succeeds.
- Deploy the controller's machine again without changes. To retry with each
  deployment of the application, set `retryToken = true` for its namespace in
  [Kubernetes state](../kubernetes-state/README.md).
- Deploy another credential, such as the previous one.
- Roll out a new version of the application.

Replacing the failed Pod alone does not resume the rotation.

### HTTPS inspection

By default, an Envoy
[forward proxy](../envoy/README.md#forward-proxy-for-runtime-destinations)
decrypts HTTPS with its own certificate authority. Agree to this with
`trust.enable` and name the containers that trust the authority.

```nix
# nix/role/workers/flake-module.nix, beside its other declarations
idr.meta.roles.workers.shopId = "444444444444";
idr.secrets."egress-psk-${meta.id}" = {sopsFile = ./egress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
```

```nix
# In the declaration
templates.shop = {
  declaration = {
    imports = [top.inputs.idr.modules.service.envoy-gateways];
    idr.mesh.id = roles.workers.shopId;
    idr.envoy.gateways.outbound = {
      id = roles.egress.egressId;
      psk = s."egress-psk-${roles.workers.id}";
      egress = {
        listeners = [];
        forwardProxy.hostnames = ["api.example.com"];
      };
    };
  };
  restrictedEgress = true;
  trust.enable = true;
};
bindings.shop = {
  template = "shop";
  namespace = "shop";
  serviceAccount = "shop";
  trustContainers = ["shop"];
};
```

Workers give Pods no direct route to external addresses unless you grant them
uplink routes or forward rules. `restrictedEgress` confirms this, and workers
with uplink routes refuse such a template. On a private physical network,
check that `idr.network.physical.extraForwardRules` allows no path around
the proxy. IDR does not interpret those rules.

Set the application's `HTTPS_PROXY` to
`mesh.templates.shop.service.idr.envoy.gateways.outbound.egress.forwardProxy.url`.
Unless the trusting containers set them, `SSL_CERT_FILE` and similar variables
point to `/run/idr-mesh/certs/ca-certificates.crt`, which adds the authority to
the system's certificates.

When the egress replaces its authority, it keeps using the previous one until
all its clients trust the new one. By default, Pods are replaced one at a time to
adopt it. With `trust.onChange = "reload"`, they receive a signal and
`trust.reload.check` proves that the application trusts the new authority. Set
`"reread"` only if the application reads the bundle for every new connection.

To pass HTTPS through without inspection, set `forwardProxy.tls = false` and
omit `trust` and `trustContainers`.

### Changes and removal

Peers, ports, PSKs and the firewall change in running Pods. Changes to what a
Pod gets at creation, such as its containers' access, mounts, DNS, `required`
or the mesh cluster, replace the Pods one at a time per workload. Replacements
respect PodDisruptionBudgets and the safeguards of
[worker maintenance](../kubernetes-drain/README.md#applications). The controller
leaves running Jobs to finish. With `onBindingChange = "none"`, the application
replaces the Pods itself. Withdrawn access always ends at once.

After a change to the template version, such as `required`, a worker that
proves the new version loses the old label. A restart of its kubelet then
stops Pods that still select the old version outside their PodDisruptionBudgets.
This includes Jobs and Pods waiting for their turn.

Each controller machine checks the bindings at deployment and retries failed
rotations. Only the active replica waits for bootstrap to install the
declaration, for approval and for workers to deliver and reload changed
credentials. It also waits for replacements if every affected Pod has a
`terminationGracePeriodSeconds` of at most 60. The binding's `wait` overrides
this. When the replica loses its lease or reaches
`idr.kubernetes-pod-mesh.timeout`, 180 seconds by default, what remains
continues in the background. The
[activation timeout](../../docs/deployment.md#connection-settings-and-timeouts)
of the controller's machine covers this wait. The deployment fails only for a
binding that needs attention within that time, such as a refused approval or a
paused rotation. Later, the binding's status shows it.

With a [telemetry collector](../telemetry/README.md), alerts report bindings
without approval, changes that stay unfinished and sustained high CPU use or
time spent applying changes.

A bound Pod can take as long as its `terminationGracePeriodSeconds` to
terminate, for example to finish calls. Set `drainSeconds` in the template to
delay SIGTERM while gateways stop sending new work. This time is part of the
Pod's `terminationGracePeriodSeconds` and applies to containers without a
`preStop` hook.

A [worker's drain](../kubernetes-drain/README.md#deploy-to-a-worker) has to
finish within the worker's `idr.kubernetes-drain.rolling.timeoutSeconds`, 480 by
default. Raise it where Pods take longer to stop. At shutdown, the wait for
another machine to drain defaults to the same limit. Set
`rolling.shutdownWaitSeconds` separately where several machines reboot together
and the wait for a turn can be longer.

A change does not replace Pods of a StatefulSet with the `OnDelete` strategy
whose `terminationGracePeriodSeconds` is above 300. Delete those yourself.
A replacement that maintenance refused is tried again after ten to twenty
minutes.

To move a service, change the binding's `namespace`. The controller can approve
the new binding as soon as deletion of the old one starts. Pods in both
namespaces may be on the mesh together until workers see the withdrawal.
Removing a binding takes its Pods off the mesh and replaces them with ordinary
ones.

Before you remove the controller, deploy without bindings and wait until
`kubectl get podmeshbindings` is empty. Keep the CRD `podmeshbindings.idr.io`
while the `idr-mesh` admission policies exist. Without it, the API server
refuses every new Pod in the cluster.
