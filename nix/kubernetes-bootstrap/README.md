## Kubernetes bootstrap

The bootstrap service does the work in a cluster that needs administrator
rights. It creates the namespaces, admission policies and grants of a
[state declaration](../kubernetes-state/README.md), the registry of
[enrolled workers](../kubernetes-enrollment/README.md) and infrastructure
such as DNS and storage drivers. It also gives ordinary Pods
[user namespaces of their own](#isolating-pods).

Run it on one or more machines. They elect one writer through the
[mesh](../mesh/README.md).

### The administration role

The API server has to be reachable over the mesh before the cluster runs any
Pod. Give all candidates the same mesh ID. It gets a
[certificate](../kubernetes-pki/README.md#certificates-of-services) with full
access, so run bootstrap only on machines of the cluster's administrators. On the
API's mesh service, allow this mesh ID to reach the API port.

In this example the machine `control` runs the role `control` with the API
server `api`. It also runs the role `administration` with the registrar `reg`
and the approver `approve` of the
[enrollment guide](../kubernetes-enrollment/README.md#configure-the-cluster), the
[drain controller](../kubernetes-drain/README.md) `maintenance` and the
[publisher](../kubernetes-state/README.md#apply-from-a-machine) `publish` of the
state declaration. Bootstrap is the service `initialize` of the same role. The
roles declare the mesh IDs in their [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/administration/flake-module.nix
idr.meta.roles.administration.initializeId = "666666666666";

# nix/role/control/flake-module.nix
idr.meta.roles.control.apiId = "aaaaaaaaaaaa";
idr.meta.roles.control.caId = "777777777777";
```

```nix
# In the administration role, which every candidate enables
top: {config, lib, ...}: let
  roles = top.self.idr.meta.roles;
  meta = roles.administration;
  cfg = config.idr.roles.${meta.name};
  bootstrapPsk = key: {sopsFile = ./bootstrap.enc.json; inherit key; generate.wireguard.psk = true;};
  root = top.config.idr.secrets."kube-${roles.kube-ca.id}".certificate.caBundle;
  control = top.self.nixosConfigurations.control.config.system.services;
  registrar = control."reg-${meta.id}".idr.kubernetes-registrar;
  maintenance = control."maintenance-${meta.id}".idr;
  drain = maintenance.kubernetes-drain-controller;
in {
  # ... generated role declarations
  imports = [top.inputs.idr.modules.nixos.certificates];

  config = lib.mkIf cfg.enable {
    system.services."initialize-${meta.id}" = {config, ...}: {
      imports = with top.inputs.idr.modules.service; [kubernetes-bootstrap kubernetes-addons certificates];
      idr.certificates.cluster = {
        id = roles.control.caId;
        psk = bootstrapPsk "ca-psk";
        rootCertificate = root;
        issue.bootstrap.client = {
          commonName = "blue:bootstrap";
          organizations = ["system:masters"];
        };
      };
      idr.mesh = {
        id = meta.initializeId;
        peers.${roles.control.apiId}.psk = bootstrapPsk "api-psk";
      };
      idr.kubernetes-bootstrap = {
        cluster = "blue";
        api = {
          server = "https://${roles.control.apiId}.mesh:6443";
          caFile = root;
          client = config.idr.certificates.cluster.issue.bootstrap;
        };
        # By the declaration's name
        states.blue.bundle = control."publish-${meta.id}".idr.kubernetes-state.bootstrap;
        enrollment = registrar.bootstrap;
        apiServers = [control."api-${roles.control.id}".idr.kube-apiserver];
        infrastructure = drain.infrastructure;
        grants =
          drain.resources
          ++ maintenance.kubernetes-enrollment-reader.resources
          ++ control."approve-${meta.id}".idr.kubelet-serving-approver.resources;
        isolation = drain.isolation;
        timeout = 600;
      };
    };
  };
}
```

API servers add the authorities that they trust to what aggregated APIs trust,
and never remove one that has not expired. Every few minutes bootstrap removes
those that no configuration in `apiServers` has, as after a
[replacement for a leak](../kubernetes-pki/README.md#after-a-leak).

A publisher can run on any machine. It needs bootstrap's part first for a new
namespace or kind of object, a new or removed controller, a change of
`writers`, `groups` or `limitedWriters`, and for each StatefulSet,
PersistentVolumeClaim or ReplicaSet that it newly declares or retires. When it
comes first, the
[publisher waits](../kubernetes-state/README.md#apply-from-a-machine) without
failing the deployment, so deploy both together in any order. On a candidate,
start the publisher after bootstrap, so that it applies such a change within the
deployment.

```nix
# In the publish service of the administration role
systemd = {
  service = {
    requires = ["initialize-${meta.id}-apply.service"];
    after = ["initialize-${meta.id}-apply.service"];
  };
  services.switch.after = ["initialize-${meta.id}-apply.service" "initialize-${meta.id}-switch.service"];
};
```

For a new cluster, see [start the cluster](../../docs/kubernetes.md#start-the-cluster).
Deploy later changes to all candidates together. When bootstrap's declaration
changes, each candidate normally waits for the elected one and fails if it
does not finish. Even an unchanged deployment
[waits for Pod isolation](#new-and-existing-clusters). If the mesh sees no
ready member of the API peer before the switch, both waits run in the
background, as at boot. Bootstrap retries until the API and the first
certificates from [step-ca](../step-ca/README.md) are available.
Every deployment also checks for damage in the background.

`timeout` covers the election, the API's startup and the whole installation.
Its default of 180 seconds suits later changes. Allow more for a first
installation, as above. Set the workers'
[`enrollmentTimeout`](../kubernetes-node/README.md) higher still, and raise the
[activation timeout](../../docs/deployment.md#connection-settings-and-timeouts)
to cover them.

Bootstrap does not undo a failed installation. Deploy a corrected or the previous
declaration to continue. What the failed one added and the new one leaves out
is [withdrawn](#infrastructure) like anything else that you remove. If the API
stays away past `timeout`, the run repeats in the background, even after a failed
deployment. It retries after 30 seconds and waits longer during a switch.
`systemctl restart initialize-<role-id>-apply.service` does it at once.

With [telemetry](../telemetry/README.md), each candidate counts runs and CPU
time since boot. See `/run/initialize-<role-id>/metrics.prom` for the last run
and `/run/initialize-<role-id>/install.prom` for the last installation or repair.
They show phase and retry times, CPU time including child processes, direct API
reads (including discovery), `kubectl` calls, writes and deletions. When the mesh
declaration and the live objects match the record, bootstrap only reads.
An alert reports a failure after 15 minutes without success, a
successful run that took over half of `timeout`, or CPU time over a quarter of
`timeout` in one run.

### Infrastructure

`infrastructure` is a list of waves, installed in order. The modules of the
[add-ons](../kubernetes-addons/README.md) and of
[KubeVirt](../kubevirt/README.md) put their waves ahead of the list, and that
of [Ceph CSI](../kubernetes-ceph-csi/README.md) puts its own behind it.
Append your own. What belongs in a namespace of Ceph CSI goes behind its
waves, with `lib.mkAfter`.

```nix
# In the initialize service, in place of its infrastructure
idr.kubernetes-bootstrap = {
  approvedReplacements = [];
  infrastructure =
    drain.infrastructure
    ++ [
      {files = [./operator/namespace.yaml ./operator/crds.yaml];}
      {
        files = [./operator/workloads];
        resources = [{
          apiVersion = "example.org/v1";
          kind = "Pool";
          metadata = {name = "main"; namespace = "operator";};
          spec.size = 3;
        }];
      }
    ];
};
```

`files` takes JSON and YAML manifests and directories of them. Put Namespaces
and CRDs first, then RBAC, configuration and workloads, and give every
namespaced object its namespace. Keep the Cilium agent's ClusterRole early, since
workers can enroll only after it. Bootstrap waits for Namespaces and CRDs to be
usable. It does not wait for Pods, which may need workers that have yet to join.

These manifests are installed with administrator rights and enter the Nix store.
Review what they grant and put Secrets in the state declaration. Keep
infrastructure in namespaces apart from applications and enrollment.

Bootstrap refuses an existing object the first time you declare it. Leave
components that are already installed out of the declaration. Once bootstrap
has recorded an object, it takes back the declared fields and recreates it
if missing. If somebody replaced it under the same name, review the new
object and add its `metadata.uid` to `approvedReplacements` to adopt it.
Remove that approval after a successful deployment. Leave out fields that a controller manages,
such as the replicas of an autoscaled Deployment. Changing a binding's role
replaces the binding, with a brief gap in access.

The template of an existing Job cannot change, so give a changed Job a new
name. Bootstrap withdraws the old one. A Job that its `ttlSecondsAfterFinished`
has removed runs again at the next deployment, so make such Jobs safe to repeat.

Once the rest of the declaration is in place, bootstrap withdraws what you
remove from a wave, from `grants` or from a state declaration, if it holds no
data: Deployments, DaemonSets, CronJobs, Jobs and Pods, Services, Ingresses,
ConfigMaps, ServiceAccounts, NetworkPolicies, PodDisruptionBudgets,
HorizontalPodAutoscalers, PriorityClasses, admission webhooks, APIServices, and
roles and admission policies with their bindings. Pods go with their workload,
but Jobs that have started finish as they are. Except for roles, admission
policies and their bindings, objects with finalizers stay. So do LoadBalancer Services,
workloads whose Pods have ephemeral volumes and all other kinds, such as
Namespaces, CRDs, custom resources, StatefulSets and
PersistentVolumeClaims. Delete them by hand once nothing depends on them. To
have bootstrap delete objects of such a kind when they come and go, declare an
inventory.

```nix
# In the initialize service
idr.kubernetes-bootstrap.inventories.grants = {
  apiVersion = "example.org/v1";
  kind = "Grant";
  resources = [{
    apiVersion = "example.org/v1";
    kind = "Grant";
    metadata.name = "shop";
    # The UID of the live namespace. A later namespace of this name gets no access.
    spec.namespaceUID.__idrNamespaceUID = "shop";
  }];
};
```

An inventory lists all objects of one kind that bootstrap should keep. It is
installed after the waves. Objects that you drop from the list are deleted
when the rest of the declaration is in place, even with finalizers or volumes.
Use it only where that deletion is safe. To withdraw them all, keep the
inventory with an empty list.

### Isolating Pods

By default every ordinary Pod runs in a user namespace of its own. Admission
sets `hostUsers = false` on new Pods and places them on workers that support
it. It rejects Pods that ask for `hostUsers = true`, and workload templates
that ask for that, for host namespaces or for raw block devices. The drain
controller checks this on every API server and replaces older Pods.

#### Exceptions

Trusted infrastructure can share the worker's users. On a worker with
[host isolation](../kubernetes-node/README.md#isolation) these are the users
of the machine. IDR's components declare the exceptions that they need in
`infrastructure`. List other accounts in `hostUsers`.

```nix
# In the initialize service, in place of its isolation
idr.kubernetes-bootstrap.isolation = drain.isolation // {
  hostUsers = [{namespace = "backup"; serviceAccount = "node-agent";}];
  # Operators that safely recreate any evicted Pod
  customOwners = [{
    namespace = "db";
    apiGroup = "example.org";
    kind = "Pool";
    resource = "pools";
  }];
  wait = "migrated";
  timeoutSeconds = 1800;
};
```

Anyone who can create workloads in the namespace can use the account, so only
trusted users may write there.

KubeVirt runs guests in launcher Pods and attaches volumes to running guests
through further Pods. `launchers` and `hotplug` cover only these Pods, when the
named KubeVirt controller creates them in a listed guest namespace. The
[KubeVirt declaration](../kubevirt/README.md#run-a-guest) supplies both.

A Pod that uses a raw block volume needs a user namespace exception. Admission
places it on a host-mode worker that supports [raw RBD](../kubernetes-ceph-csi/README.md#raw-block-volumes).
List accounts that use a different block driver in `rawDevices` to require
only host mode.

#### New and existing clusters

A new cluster isolates Pods from the first one. An existing cluster keeps its
old policy while you deploy its workers, whose drains prove that they support
isolation. Once these workers have room for the running Pods, new Pods are
isolated and older ones are replaced one at a time. Replacements respect
PodDisruptionBudgets and the same
[volume rules](../kubernetes-drain/README.md#applications) as drains.

Admission protects the settings ConfigMap `kube-system/idr-pod-isolation`
against deletion. If the settings are lost, Pod creation continues with
Kubernetes defaults until bootstrap restores the policy. During that gap,
Pods can share the worker's users and raw devices lose their placement checks.

With `rollout = "immediate"`, new Pods are isolated at once. Workers without
support then cannot be drained until other workers have room for their Pods.

`wait` selects how long a deployment waits.

| Value | The deployment waits until |
| --- | --- |
| `"prepared"` | the policies are installed |
| `"enforced"`, the default | every API server isolates new Pods, or a staged rollout waits only for workers that support isolation |
| `"migrated"` | all automatic replacements are Ready too |

`timeoutSeconds` limits this wait, which starts after bootstrap and after a
worker drain on the same machine. With `"migrated"`, raise it when workers on
other machines have to be upgraded first. IDR sets the
[activation timeout](../../docs/deployment.md#connection-settings-and-timeouts)
to cover bootstrap and this wait, including a drain on the same machine and
publishers that wait for those workers.
The rollout continues in the background after a timeout, or when a staged
rollout still waits for workers. Until it enforces isolation, new Pods share
their worker's users. An alert reports a rollout that has waited a day for
workers. Follow it with API access.

```sh
kubectl get configmap -n kube-system idr-pod-isolation-status -o jsonpath='{.data.status}' | jq
```

- `blocked` lists Pods that wait for something, such as a disruption budget or
  a suitable worker. They continue by themselves.
- `failed` lists Pods whose successor is missing or not Ready.
- `manual` lists work that is left to you. This covers Jobs that may have
  started, virtual machines, Pods of controllers outside `customOwners` and
  standalone Pods that no
  [state declaration](../kubernetes-state/README.md#replacing-pods-and-jobs)
  owns.

A Pod of an `OnDelete` StatefulSet is replaced only if it already runs the
current template, so finish pending updates first. Outside the state
declaration's namespaces, also list the namespace in `statefulSetNamespaces`.

#### Withdraw an exception

Remove the exception and correct the workload's template in the same
deployment. Pods that still share the worker's users are evicted as soon as
their disruption budgets and volumes allow, even if admission rejects their
successors. The deployment waits until they have stopped. It fails if
successors are still rejected after three minutes. Set
`waitForRevocation = false` to leave this to the alerts.

Started Jobs are never evicted or repeated. They finish as they are and the
deployment does not wait for them. Virtual machines and their attached volumes
are not evicted either, but the deployment waits until you migrate or restart
the machine or unplug the volume.

To bring an exception back, deploy the previous configuration. Controllers can
then create the Pods that admission had rejected.

`enable = false` ends the rollout and returns new Pods to Kubernetes'
defaults. Pods that are already isolated keep running.

### Operation

Add a candidate by deploying the same role. To retire one, remove the service.
Keep the cluster name and the registry's name for the life of the cluster.
A registrar can also be added later. Keep `enrollment` to protect its registry
against deletion. To change the ClusterRole of the Cilium agent, follow
[Change the agent grant](../kubernetes-enrollment/README.md#change-the-agent-grant).

If somebody changed or deleted what bootstrap installed, the next deployment of
a candidate puts it back in the background. To do it now and see the result, run
`systemctl restart initialize-<role-id>-apply.service`. This does not bring back
data, such as the custom resources that were deleted with their definition. If the
service names an object that it cannot change or did not install, delete that
object and repeat the command. **Do not delete one that holds data**, such as a
PersistentVolumeClaim, a Namespace or a CRD, which take everything in them along.
Leave it out of the declaration instead. An existing namespace can be
[taken over without bootstrap](../kubernetes-state/README.md#without-the-bootstrap-service).

Back up the Kubernetes data store as a whole. Only a backup brings back the
enrollment namespace and the ConfigMap `kube-system/idr-kubernetes-bootstrap`,
where bootstrap records its objects. Bootstrap refuses copies of them. If you lose
one, stop enrollment and bootstrap and restore the entire store from one
consistent snapshot. Before starting them again, account for workers registered
or retired and credentials issued since the snapshot.
