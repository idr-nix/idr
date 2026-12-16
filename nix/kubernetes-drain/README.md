## Kubernetes worker drains

Some changes to a [worker](../kubernetes-node/README.md), such as its storage
or network placement, cannot keep its Pods running. A deployment with such a
change first moves the Pods to other workers. One drain controller per cluster
lets workers take turns, evicts their Pods through the Kubernetes API and
reopens each worker once it is Ready again. The controller also
[replaces single Pods](#replace-single-pods).

### Set up a cluster

Run the controller on the mesh. This role reads the identities of the workers
from the cluster's [enrollment registry](../kubernetes-enrollment/README.md).

```nix
# In the cluster administration role
top: {...}: let
  psk = key: {sopsFile = ./maintenance.enc.json; inherit key; generate.wireguard.psk = true;};
  username = "blue:drain";
  root = top.config.idr.secrets."kube-<id>".certificate.caBundle;
in {
  imports = [top.inputs.idr.modules.nixos.certificates];
  system.services.maintenance = {config, ...}: let
    inherit (config.idr.certificates.cluster) issue;
    api = {
      server = "https://aaaaaaaaaaaa.mesh:6443";
      caFile = root;
      client = issue.drain;
    };
  in {
    imports = with top.inputs.idr.modules.service; [
      kubernetes-drain-controller
      kubernetes-enrollment-reader
      certificates
    ];
    idr.certificates.cluster = {
      id = "777777777777";
      psk = psk "ca-psk";
      rootCertificate = root;
      issue = {
        https.domains = ["dddddddddddd.mesh"];
        drain.client.commonName = username;
      };
    };
    idr.mesh = {
      id = "dddddddddddd";
      peers."aaaaaaaaaaaa".psk = psk "api-psk";
      peers."222222222222" = {
        psk = {sopsFile = ./workers.enc.json; key = "drain-peer"; generate.wireguard.psk = true;};
        inbound.drain = {proto = "tcp"; port = 9444;};
      };
    };
    idr.kubernetes-enrollment-reader = {
      inherit api username;
      cluster = "blue";
    };
    idr.kubernetes-drain-controller = {
      inherit api username;
      inherit (config.idr.kubernetes-enrollment-reader) bindingCommand;
      port = 9444;
      serving = issue.https;
      maxConcurrentTurns = 1;
    };
  };
}
```

The [bootstrap role](../kubernetes-bootstrap/README.md#the-administration-role)
installs the `resources` of both services and takes the controller's
`isolation` and `infrastructure`. Name the controller's user in `maintenance`
of the [state declaration](../kubernetes-state/README.md), which admits it to
the applications' namespaces. If the API servers are behind a load balancer,
list the address of each in `apiServers`.

For overlapping maintenance, raise `maxConcurrentTurns` on all controller
replicas. A second machine may drain once the first has stopped its workers.
The controller checks the remaining hosts' capacity and waits for replacement
Pods during each drain. Maintenance and returns can overlap. Leave the
default of one for clusters without that spare capacity.

The ConfigMap `kube-system/idr-worker-drain` records all current turns. Preserve
it, and never replace it to free a busy controller. The controller frees the
turn of a worker whose Node is gone, as after its retirement. A worker ends a
turn of its own that its machine no longer records, as after a restore of
etcd, at its next request for a turn or within 20 minutes. The controller's
metrics name the worker that holds the turn. Alerts report a turn held for
half an hour, refused or cancelled drains, a worker away for a day after a
shutdown drain and a controller using over half a CPU core for ten minutes.

The [worker example](../kubernetes-node/README.md#configure-a-pool) has the other
side, the peer and `idr.kubernetes-drain.controller`. The
[add-ons](../kubernetes-addons/README.md#install) extend `managedDaemonSets` with
their DNS cache, which runs on every worker.

A worker without a controller sets `rolling.enable = false`. Deployments that
need a drain then fail. To give an existing worker a controller, enable it in
a deployment of its own before changing anything else on the worker.

Without a controller, kubelet asks logind for time to terminate Pods on
shutdown. On an isolated worker this requires polkit. The machine setting
`security.polkit.enable = true;` enables polkit for the entire host.
To accept abrupt shutdown, set `shutdownGracePeriod` and
`shutdownGracePeriodCriticalPods` to `"0s"` in the kubelet settings
and leave `shutdownGracePeriodByPodPriority` empty.

### Applications

A drain moves Pods of Deployments, ReplicaSets and StatefulSets, and of the
custom controllers in bootstrap's
[`customOwners`](../kubernetes-bootstrap/README.md#exceptions). Protect their
availability with PodDisruptionBudgets. Finished Pods of any owner, such as
those of completed Jobs, are evicted first. A running Job Pod, a Pod that is
still terminating or that its controller is about to remove or to replace, or a
worker that is not Ready makes the deployment wait before anything is evicted.
Other Pods on the worker make it fail.

- A Job's Pod is never evicted, since the Job would run it again. The drain
  waits for it within `rolling.timeoutSeconds`, so a Job that runs longer makes
  the deployment fail. Raise the limit on such workers, or deploy after the
  Job. The worker stays open while the drain waits, so a CronJob can start new
  Pods there meanwhile.
- A standalone Pod of a [state declaration](../kubernetes-state/README.md#replacing-pods-and-jobs)
  moves as for a [replacement](#replace-single-pods): the drain asks its
  publisher to create it again and waits until it is Ready on another worker.
  This needs bootstrap's `isolation` from the controller, as in the
  [bootstrap example](../kubernetes-bootstrap/README.md#the-administration-role).
  While the publisher is down, the deployment waits. Do not bind such a Pod to
  its worker with `nodeName`.
- Move or stop other standalone Pods, static Pods and Pods of other custom
  controllers yourself. A Pod of a custom controller cannot move with a
  PersistentVolumeClaim.
- List DaemonSets as [node services](#node-services).

Do not cordon the worker beforehand. The controller takes the cordon itself
and refuses a worker that is already cordoned.

Application `hostPath` volumes block a drain. An `emptyDir` does too, since its
data is lost. If that data is disposable, say so on the Pod template. The
annotation covers every `emptyDir` of the Pod and has to be on the running Pods
before the drain.

```nix
# In a Deployment of the state declaration
spec.template.metadata.annotations."idr.io/disposable-empty-dir" = "true";
```

A Pod with a PersistentVolumeClaim moves if the controller's `storageClasses`
approves its class, as in `storageClasses.files = "cephfs.csi.ceph.com";`.
Approve a class only if its driver can attach every volume of the class,
including those provisioned by hand, on any eligible worker. The controller
checks that the scheduler can place the Pod on another worker, as for a
[replacement](#replace-single-pods), and waits for a Ready replica there with
the same volume. It evaluates the requests of all containers, the node
selector, affinity and host ports. It refuses a custom scheduler, a
RuntimeClass, scheduling gates, resource claims and a required topology spread.
The Pod's template has to ask for the placement and requests that the Pod has.
A Pod with a [raw block volume](../kubernetes-ceph-csi/README.md#raw-block-volumes)
moves only to another worker that enables them, and only if one worker at a
time can attach the volume.

On a worker with node services, every evicted Pod needs a Ready replacement on
another worker before the next Pod leaves, unless it still waits for a
preloaded image. Use preferred Pod anti-affinity there, since a required one
blocks the drain. In both cases only workers without taints count as
destinations. During a rollout, a new Pod of any ReplicaSet of the same
Deployment can take over. A StatefulSet has to replace the same Pod by
name. In either case the claims and their mount paths must stay the same.

### Node services

The controller evicts DaemonSet Pods after the applications have left and
reopens the worker when their replacements are Ready. A stateless DaemonSet
needs no declaration. Mark an `emptyDir` disposable with
`idr.io/disposable-empty-dir: "true"` on the Pod template.

A DaemonSet with `hostPath` volumes, as most log collectors have, needs their
exact names and paths in `managedDaemonSets`, keyed by namespace and name.
The drain leaves their contents on the worker, so list
only paths whose contents the DaemonSet's next Pod can take over. On isolated
workers its account also needs an
[exception from Pod isolation](../kubernetes-bootstrap/README.md#exceptions).

```nix
# In the cluster administration role
{
  system.services.maintenance.idr.kubernetes-drain-controller.managedDaemonSets."operations/node-logs".hostPaths = {
    varlog = "/var/log";
  };
}
```

On its Pod template, set the annotation `idr.io/daemon-maintenance` to
`"true"`, and `idr.io/disposable-empty-dir` if it has an `emptyDir`. It cannot
use PersistentVolumeClaims or tolerate every taint. A drain waits for the
worker's Pod of the DaemonSet to be Ready, unless it comes from the current
template: such a Pod can wait for images that the worker's own deployment
brings. The rollout on other workers does not hold the drain.

### Storage drivers and virtual machines

Node plugins of [Ceph CSI](../kubernetes-ceph-csi/README.md) and KubeVirt's
handler use host paths and devices that the controller has to know. IDR's
declarations describe them in `managedInfrastructure`. Leave these DaemonSets
out of `managedDaemonSets`.

```nix
# In the cluster administration role
top: {pkgs, ...}: let
  kv = top.idr-lib.kubevirt pkgs {
    guests.guests = {};
  };
in {
  system.services.maintenance.idr.kubernetes-drain-controller = {
    inherit (kv) managedInfrastructure capabilities;
    kubevirtNamespaces = builtins.attrNames kv.state.namespaces;
  };
}
```

Merge the maps of several declarations with `//` and their `capabilities`
with `++`. In bootstrap, put the controller's `infrastructure` after
KubeVirt's, since it protects KubeVirt's objects during a migration.

For a custom driver, design the worker's `capabilities`, `releaseChecks`
and `restageChecks` under `idr.kubernetes-drain` to read local files or
query the driver over a Unix socket. The maintenance units run these checks
as root with a private `/dev` and only Unix sockets by default.

In the namespaces of `kubevirtNamespaces`, a drain moves running guests as
the `evictionStrategy` of their VirtualMachine says. Only trusted users may
write there. A VirtualMachine takes part with these settings, made before it
starts.

```yaml
spec:
  runStrategy: Always
  template:
    metadata:
      annotations:
        idr.io/disposable-empty-dir: "true"
    spec:
      evictionStrategy: LiveMigrateIfPossible
```

`LiveMigrate` live-migrates the guest, and refuses the drain if KubeVirt
does not report the guest as live-migratable. `None` evicts the launcher Pod:
KubeVirt shuts the guest down, and the VirtualMachine starts it again on
another worker. This needs `runStrategy: Always`: with `RerunOnFailure`,
KubeVirt leaves a guest off after a clean shutdown.
`LiveMigrateIfPossible` migrates a live-migratable guest and evicts the
launcher of any other. A guest that restarts and that no other worker can
host, as with a PCI device that only its worker has or a
`kubernetes.io/hostname` node selector, starts again once its worker reopens,
after the boot at a shutdown: the drain does not wait for it elsewhere. Give
a guest with such a node selector `evictionStrategy: None`: KubeVirt still
reports it as live-migratable, and the drain does not migrate a pinned guest.
The controller judges the room on other workers from the launcher Pod, as for a
Pod with a claim. Where it cannot, as for a launcher with a RuntimeClass, the
guest has to start on another worker. Its metrics count the restarts, by
whether the guest stays on its worker. The volumes of a launcher, the guest's
disks among them, follow the rules for [applications](#applications), but the
claims of a guest that stays on its worker need no approved class. A guest with
hotplugged volumes moves only by live migration.

For a live migration, another Ready worker without taints has to run the
handler and have room for the guest. Each Node's `kubernetes.io/hostname` label
has to equal its name. Migrate or stop other guests yourself, including
instances without a VirtualMachine. Allow for the migrations, and for restarted
guests to shut down and start again, in the drain's timeout.

### Storage drivers and virtual machines

Node plugins of [Ceph CSI](../kubernetes-ceph-csi/README.md) and KubeVirt's
handler use host paths and devices that the controller has to know. IDR's
declarations describe them in `managedInfrastructure`. Leave these DaemonSets
out of `managedDaemonSets`.

```nix
# In the cluster administration role
top: {pkgs, ...}: let
  kv = top.idr-lib.kubevirt pkgs {
    managedHandler = true;
    guests.guests.serviceAccounts = ["launcher"];
  };
in {
  system.services.maintenance.idr.kubernetes-drain-controller = {
    inherit (kv) managedInfrastructure;
    kubevirtNamespaces = ["guests"];
  };
}
```

Merge the maps of several declarations with `//`. In bootstrap, put the
controller's `infrastructure` after KubeVirt's, since it protects KubeVirt's
objects during a migration.

In the namespaces of `kubevirtNamespaces`, a drain live-migrates running
guests. Only trusted users may write there. A VirtualMachine takes part with
these settings, made before it starts.

```yaml
spec:
  template:
    metadata:
      annotations:
        idr.io/disposable-empty-dir: "true"
    spec:
      evictionStrategy: LiveMigrate
```

KubeVirt has to report the guest as live-migratable, and another Ready worker
without taints has to run the handler. Each Node's `kubernetes.io/hostname`
label has to equal its name. The controller never evicts or shuts down a guest.
Migrate or stop other guests yourself, including instances without a
VirtualMachine. Allow for the migrations in the drain's timeout.

### Deploy to a worker

Deploy with [`deploy`](../../docs/deployment.md) as usual. Restarts and
compatible upgrades of the worker's daemons leave the Pods running. Changes to
[guarded settings](../systemd/README.md#services-with-surviving-workers), such
as storage, placement and devices, start a drain. With `--boot`, they take
effect at the next boot.

A shutdown through logind, as `reboot`, `poweroff` and `shutdown` make, drains
the workers too. Each waits up to `rolling.shutdownWaitSeconds` for its
cluster's turn, drains as in a deployment and stops. The wait defaults to
`rolling.timeoutSeconds` to allow another machine to drain first. If the
controller cannot say who holds the turn for a minute, the worker stops
without a drain. Once the turn comes, the drain can hold up the shutdown
for `rolling.timeoutSeconds`, as
while a disruption budget refuses an eviction, and a cancel of the drain as
long again. Logind waits up to its `InhibitDelayMaxSec`, which the module sets
to allow for all of it. Once the worker has stopped, other workers can take the
turn, and its Node stays cordoned. After the boot, once its kubelet can start,
as when the [version check](../kubernetes-node/README.md#maintenance) lets it,
the worker waits for the turn again and returns once its `serviceProbe`
succeeds. Until then, the turn stays free, and deployments go ahead without the
worker, which returns on the generation that is live then. If a worker or its
machine does not come back, [retire it](#retire-a-worker). A worker whose turn
does not come in time, as when all machines shut down at once, stops without a
drain, and so does one whose drain fails or runs out of time. Its Pods then end
with the machine. By default Kubernetes replaces a Deployment's Pods elsewhere
after the Node has been unreachable for five minutes. A StatefulSet can wait
until the worker returns.
Kubelet's own graceful node shutdown is off on workers with a controller, since
it would end the Pods before the drain.

`rolling.timeoutSeconds`, 480 by default, separately limits the wait for a turn
in a deployment, the drain and the return of the worker. The turn also waits
while the controller or the API servers are down, and while a start condition
holds back the kubelet, such as the
[version check](../kubernetes-node/README.md#maintenance) after a boot. If the
drain fails or runs out of time, the controller reopens the worker and the
deployment fails. A machine that restarts
during a turn ends it after the boot, or with its next deployment if that comes
first: it cancels the drain, or reopens the worker on the generation that
booted. A machine that stays up also ends a turn that a stopped deployment
left, or returns a worker whose return failed, within about 40 minutes by
default. A worker that was stopped for a switch waits for a rollback or a reboot
instead; until then a deployment of another generation fails. The worker returns only after its
[`serviceProbe`](../kubernetes-node/README.md#configure-a-pool) succeeds, so
keep a backend of that Service on another worker. The
[activation timeout](../../docs/deployment.md#connection-settings-and-timeouts)
includes the drain, the longest concurrent switch job and the waits after the
workers return. These include publishers that wait for the workers and the
wait for Pod isolation. A deploy-rs rollback can need a drain too, and can be
blocked like any other.

For a change to the kubelet [budget bundle](../kubernetes-node/README.md#maintenance)
alone, `rolling.wait` gives the switch 30 seconds by default to get a turn.
If the turn is still busy, the worker queues the change. Set it to `0` to
queue immediately, or to `null` to fail the switch if the turn is still
unavailable after `timeoutSeconds`. Once a drain starts, the switch waits
for it and the worker's return. A change that cannot be queued needs a
positive wait or `null`. A [newer minor version of Kubernetes](../kubernetes-node/README.md#maintenance)
is always queued.

The worker tries a queued change again after a failure
or a restart, until it applies or a newer deployment replaces it. The worker's
metrics tell whether the live generation's bundle is selected. Alerts report a
bundle pending for hours, or for minutes after a failed maintenance.
`idr-kubernetes-drain status` on the machine names the reason.

A new bundle with the same contents, such as one rebuilt by a nixpkgs update,
needs no turn. Adding or removing the bundle drains the worker.

### Several workers on one machine

A deployment that changes several workers of one cluster on a machine, as a
change to a shared disk does, drains them in one turn, and so does a shutdown.
Each worker proves its machine as the [capability](#worker-capabilities)
`host`. The workers are cordoned together, once the other machines have room
for all their Pods, judged as for a Pod with a claim [above](#applications).
The controller plans the live migrations first and checks room for the
other Pods alongside them. It counts each planned PVC attachment against
its destination's CSI limit. Pods move one at a time. A guest that cannot
move to another machine needs a separate turn for its own worker.

Give independent clusters distinct, stable names in their worker registrations.
Node names can repeat across clusters. Each worker service uses only its own
registrar's [retirement list](#retire-a-worker).

Workers of several clusters take their clusters' turns one after another, in
the order of the cluster names. In a deployment the shortest
`rolling.timeoutSeconds` among the workers limits the entire wait for those
turns. The switch runs once all of them have drained.
If one cluster refuses its drain, or its turn does not come in time, the turns
already taken end and the deployment fails. At a shutdown, the other clusters
drain regardless, but a drain that fails or runs out of time ends the drains of
all of them.

After the boot, each cluster can reclaim its own turn, start its workers
and reopen them independently. A cluster waiting for a controller, kubelet
or readiness check keeps its own record. Until all have returned, no
worker on the machine can drain again. A deployment that needs another drain
fails, a shutdown skips it and queued changes and volume moves wait. If a worker
cannot return, [retire it](#retire-a-worker), and the others return without it.
Keep its drain controller until it has returned or retired.

### Worker capabilities

A worker proves what it supports, such as Pod user namespaces, whenever its
kubelet starts. The controller then sets the Node label
`idr.io.node-restriction.kubernetes.io/<capability>`. With NodeRestriction
enabled on the API servers, kubelets cannot set it themselves. The controller
waits for capabilities that it does not list. The declarations of
[KubeVirt](../kubevirt/README.md#install) and
[Ceph CSI](../kubernetes-ceph-csi/README.md#choose-the-workers) export the
`capabilities` that their workers prove.

To add a capability of your own, give the worker a command that tests it and
allow the name on the controller.

```nix
# In the worker role
{pkgs, ...}: {
  system.services.pool.idr.kubernetes-drain.capabilities.fast-disk = [
    (pkgs.writers.writeNu "fast-disk" ''
      if not ("/dev/disk/by-label/fast" | path exists) {
        print --stderr "no fast disk"
        exit 1
      }
      print "v1"
    '')
  ];
}
```

```nix
# In the cluster administration role
{
  system.services.maintenance.idr.kubernetes-drain-controller.capabilities = ["fast-disk"];
}
```

The output is the label's value. Exit status 1 removes the label, and 75 means
that the answer is not known yet.

If services of the machine hold resources for the worker's Pods, list commands
in `releaseChecks` that succeed once these are released. The drain waits for
them before it stops the worker.

### Stage volumes again

A storage driver can need a volume staged anew on a worker, as after a replaced
key. List commands in `restageChecks` that print the names of such
PersistentVolumes, one per line, and exit with status 75 while they cannot
tell yet. The worker runs them every 15 minutes. If they name a volume, the
worker takes its cluster's turn, cordons its Node and moves the Pods that use
the volume, under the rules of a [drain](#applications). Its other Pods keep
running. Once the kubelet has unstaged the volumes, which the commands no
longer print then, the worker reopens. While the disruption budget of one of
these Pods does not allow its eviction, the worker does not take the turn, and
tries again later. If the controller refuses the turn, as for a standalone
Pod that no declaration owns, the worker tries smaller groups of volumes in
separate turns. It reports any volumes still refused and tries again on the
next run.

### Replace single Pods

Other trusted controllers can ask for the replacement of a Pod. Map each one's
name to its API user in bootstrap's `isolation.requesters`, and grant that user
access to `podreplacements`.

```yaml
apiVersion: idr.io/v1
kind: PodReplacement
metadata: {namespace: shop, name: rotate-web-0}
spec:
  pod: {name: web-0, uid: 5f0c1c0e-6f0f-4f43-9d5e-3f5f0a5c7b21}
  requester: rotate
  mode: Replace
```

`Replace` evicts the Pod when its siblings are Ready, admission accepts the
current template, a worker has room and the volumes can follow. `Evict` is for
a Pod that has to stop, whether or not a successor can start. It still respects
disruption budgets and data on an `emptyDir`. Neither mode touches virtual
machines. `Evict` accepts a Pod of a Job only before a worker has it, and
`Replace` never does.

| `status.phase` | Meaning |
| --- | --- |
| `Blocked` | The controller tries again. |
| `Refused` | A person has to act. Create a new request afterwards. |
| `Done` | The Pod is gone. After `Replace`, also check `replacementUID`. It names the Ready successor and is empty if there is none. |

Delete a request to cancel it before its eviction. One replacement or drain
runs at a time.

The CSI drivers of inline volumes that the worker fills anew for each Pod go
into `ephemeralDrivers`, as the [Pod mesh](../kubernetes-pod-mesh/README.md)
does. Otherwise such a volume blocks the Pod's move.

### Retire a worker

To take a worker out of service for good, add its Node name to the registrar's
[`retired`](../kubernetes-enrollment/README.md#retirement). Pass that list to
the machine under the worker's service name, here `pool`, even if the same
deployment removes that service. Deploy both roles together, in any order.
Start a replacement first if the remaining workers lack room for
its Pods: a guest that no other worker can host stays off until one can. Copy
local volumes that you want to keep.

```nix
# In the worker role
top: {...}: let
  registrar = top.self.nixosConfigurations.control.config.system.services.reg.idr.kubernetes-registrar;
in {
  idr.kubernetes-drain.retire.pool = registrar.retired;
}
```

The deployment drains the worker as for a
[guarded change](#deploy-to-a-worker), and can be blocked like it. The
controller leaves the Node cordoned and marks it retired. The worker stays
closed in every later generation, but once the registrar has retired it, its
other units fail at their next start. So remove its service in the same
deployment, or delete its machine before you deploy to it again, as for a
machine of a pool. The machines of a pool can share the list, since each
retires only its own worker. For a lost machine, the registrar's list alone
suffices.

A worker that has not returned from a shutdown has already drained, so it retires
without another drain. With `--boot`, it retires after the boot.

A worker without a controller retires only once its Pods are gone, including
those of DaemonSets. Move them yourself before the deployment. Without a
registrar, delete the Node once its kubelet has stopped.

### Workers without a registrar

Workers with preissued credentials need an identity for drains. On each, set
`enrollment.bindingFile` to its binding and `enrollment.signDrain` to a signing
command. On the controller, `bindingCommand` gets a Node name as its last
argument and prints the binding of that worker.

```json
{"version":1,"cluster":"blue","nodeName":"east.222222222222.mesh","nodeUID":"<registered UID>","publicKey":"<base64 Ed25519 public key>"}
```

Create a binding only after verifying the worker's first registration.
`bindingCommand` has to fail for retired names and replaced Node UIDs. The
signing command reads a challenge from standard input and signs the ASCII
text `idr-kubernetes-drain-v1`, one zero byte and the challenge with the
worker's private key. It prints the signature in base64. Keep the key and the
binding with the worker's data.
