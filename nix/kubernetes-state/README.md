## Kubernetes state

Declare the applications of a cluster as native Kubernetes objects in Nix. A
publisher applies them with a limited account. In the namespaces it manages, it
removes what the declaration no longer contains, and admission keeps other
writers out.

### A declaration

One declaration can hold all applications. To give a team a publisher of its own,
see [several publishers](#several-publishers).

```nix
# cluster.nix
{config, ...}: {
  name = "blue";
  publisher = "blue:publisher";
  bootstrapUser = "blue:bootstrap";
  maintenance = "blue:drain";
  wait = true;
  secrets.web-token = {sopsFile = ./web.enc.json; key = "token"; generate.password = {};};
  secrets.web-token-previous = {previousOf = config.secrets.web-token; retainFor = 172800;};
  namespaces.shop = {
    writers = ["blue:admin"];
    # A Deployment and its Service
    files = [./web.yaml];
    resources = [{
      apiVersion = "v1";
      kind = "Secret";
      metadata.name = "web";
      data.token = config.secrets.web-token;
      data.previous = config.secrets.web-token-previous;
    }];
  };
}
```

`publisher` is the user of the client certificate of whoever
[applies](#apply-from-a-machine) the declaration. `maintenance` is the user of
the [drain controller](../kubernetes-drain/README.md), which moves and replaces
Pods in all these namespaces.

`files` takes public YAML and JSON, such as a chart rendered at build time. A
[secret](../secrets/README.md#secrets-in-module-options) can stand for any
value in `resources`, also one of an [IDR certificate](../idr/certs/README.md). The
publisher encodes a secret under a Secret's `data` itself, so its file holds the
plain value. Leave out fields that another controller manages, such as the
replicas of an autoscaled Deployment.

Encrypt Secrets at rest in Kubernetes, restrict reads and keep their contents out
of audit logs. A Deployment, StatefulSet or DaemonSet replaces its Pods when a
declared Secret changes that their environment reads. For a program that reads
the files of a Secret volume only at startup, annotate the workload with
`idr.io/restart-on-secret-change: "true"`. The publisher notices these changes
through a digest in the Pod template, keyed with the Secret `idr-secrets-key`
that it creates in the namespace.

[`idr-rotate-keys --generated`](../../docs/key-rotation.md#generated-secrets)
replaces the generated `web-token` when it is due, and one deployment within a day
brings it to the Pods. Omit `generate` for a value that you set yourself.

Old and new Pods run side by side during that rollout. For a credential that
they use among themselves, `web-token-previous` above keeps the value before the
last change for two days from the rotation, as
[`previousOf`](../secrets/README.md#keep-the-previous-value-during-rotation)
describes. Let the program accept both keys, and present the previous one where
the current one is refused. When the time is up, the publisher writes the Secret
again without a deployment, and the Pods that read it are replaced once more. If
an outside service checks the credential, keep the old one valid there until the
rollout has finished.

To omit the overlap, set `retainFor = 0` on the previous secret in the
deployment that rotates the value. Old Pods still know the old value until
they stop, and a failed rollout with `wait` can still restore it.

### Delegate a namespace

A declared namespace belongs to the declaration alone. The publisher deletes
the stateless objects that it created there once the declaration no longer
contains them. Keep other work in namespaces that you leave out.

Admission lets only the publisher, `bootstrapUser`, `maintenance`, `writers`, `groups`,
`controllers` and Kubernetes itself change anything in the namespace, including
the status of its objects. Anybody with the rights may write Events. Kubernetes
itself means the API servers, the scheduler, the kubelets and all service
accounts of `kube-system`, so let only administrators write there. List the
operators of other software that act on your objects. `writers` and `groups`
grant no RBAC rights. The namespaces enforce the `restricted` Pod Security
level. Relax it with `podSecurity` only for trusted workloads.

`limitedWriters` next to `namespaces` admits a controller to all these namespaces
for certain resources only. The
[add-ons](../kubernetes-addons/README.md#install) use it for Cilium.

Give the publisher a user without any other rights. Whoever can create
workloads in a namespace can use its Secrets and service accounts, so keep
privileged accounts elsewhere. The publisher gets rights for the declared
built-in kinds and for cleanup. Add rules for other kinds, and for controllers
that need access.

```nix
# cluster.nix
{
  namespaces.shop = {
    publisherRules = [{
      apiGroups = ["example.org"];
      resources = ["databases"];
      verbs = ["get" "create" "patch"];
    }];
    controllers."database-monitor" = [{
      apiGroups = ["example.org"];
      resources = ["databases"];
      verbs = ["get" "list" "watch"];
    }];
  };
}
```

The [bootstrap service](../kubernetes-bootstrap/README.md) creates the
namespaces, policies and grants when you give it the declaration's `bootstrap` in
its `states`. It keeps their Pod Security level up to date and withdraws the
policy and grants of a namespace that you remove. The namespace and its objects
stay. Set `bootstrapUser` to its certificate's user once for the whole
declaration, including imported namespaces. Otherwise include that user in
each namespace's `writers`. Bootstrap refuses namespaces that already exist.

#### Several publishers

Give each team a declaration with a `name`, a `publisher` and namespaces of its own,
and run a [publisher](#apply-from-a-machine) for each, on one machine or on several.
A publisher reads and writes nothing in the others' namespaces. Each declaration
names the drain controller in `maintenance` and imports the
[add-ons' `state`](../kubernetes-addons/README.md#install) for Cilium. Bootstrap takes
all declarations, here the one of the service `depot`, in a role of the same name,
with limits:

```nix
# In the initialize service, in place of its states, with control as in the
# bootstrap guide
idr.kubernetes-bootstrap.states = {
  blue.bundle = control."publish-${meta.id}".idr.kubernetes-state.bootstrap;
  depot = {
    bundle = control."depot-${top.self.idr.meta.roles.depot.id}".idr.kubernetes-state.bootstrap;
    allowed.namespaces = ["depot" "depot-*"];
  };
};
```

With `allowed`, the machine is not built if the declaration has other namespaces or a
Pod Security level below `restricted`. `allowed.podSecurity` relaxes the latter. Use
it only for a team that you trust with the workers, since privileged Pods can take
them over.

A namespace has one publisher. Let others work in it through `controllers`.

#### Without the bootstrap service

Install the same bundle with a privileged user, for example to take over an
existing namespace. Set `bootstrapUser` to that user and build the bundle from
the [flake](#apply-with-a-command).

```sh
nix build .#bootstrap -o bootstrap
kubectl create -f bootstrap/new/shop
```

If the namespace exists, the second command fails. Stop there. Review the
namespace's current owner, its workloads, Secrets and storage. Objects that the
declaration does not contain stay, so delete those that you no longer need. Set
the Pod Security level you want and look at the namespace once more. Then
approve exactly that `resourceVersion`.

```sh
kubectl get namespace shop -o yaml
kubectl annotate namespace shop --resource-version="${reviewed_version:?}" idr.io/namespace-owner=blue
```

The publisher refuses an object that it did not create. Hand over each existing
object that the declaration contains. From then on the publisher overwrites it and
treats it as its own, also when you drop it from the declaration.

```sh
kubectl annotate -n shop deployment/web service/web idr.io/state=blue
```

When all declared namespaces are created or approved, install the policies and
then the rights. Repeat this when they change.

```sh
kubectl apply --server-side -f bootstrap/admission
kubectl apply --server-side -f bootstrap/access
```

Leave out `bootstrap/maintenance`. Only the bootstrap service can install these
rights together with the policies that limit them.

To release a namespace, remove its entry and apply. Then delete its grants,
policy and binding and the annotation `idr.io/namespace-owner` with the
privileged user.

### Apply from a machine

Run the publisher on one machine or on several for availability. Give its
replicas the same declaration and application secrets and deploy them
together. Each keeps its own record of the last successful run. The roles declare
the mesh IDs of their services in their
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/administration/flake-module.nix
idr.meta.roles.administration.publishId = "ffffffffffff";

# nix/role/control/flake-module.nix
idr.meta.roles.control.apiId = "aaaaaaaaaaaa";
idr.meta.roles.control.caId = "777777777777";
```

```nix
# In the administration role, which imports modules.nixos.certificates
system.services."publish-${meta.id}" = {config, ...}: let
  inherit (top.self.idr.meta.roles) control kube-ca;
  root = top.config.idr.secrets."kube-${kube-ca.id}".certificate.caBundle;
in {
  imports = with top.inputs.idr.modules.service; [kubernetes-state certificates];
  idr.mesh = {
    id = meta.publishId;
    peers.${control.apiId}.psk = {sopsFile = ./publisher.enc.json; key = "api-psk"; generate.wireguard.psk = true;};
  };
  idr.certificates.cluster = {
    id = control.caId;
    psk = {sopsFile = ./publisher.enc.json; key = "ca-psk"; generate.wireguard.psk = true;};
    rootCertificate = root;
    issue.publisher.client.commonName = "blue:publisher";
  };
  idr.kubernetes-state = {...}: {
    imports = [./cluster.nix];
    api = {
      server = "https://${control.apiId}.mesh:6443";
      caFile = root;
      client = config.idr.certificates.cluster.issue.publisher;
    };
  };
};
```

[step-ca](../kubernetes-pki/README.md#certificates-of-services) imports this
service's module for the certificate.

A deployment applies the declaration when its content, its secrets, `wait` or
the API address differ from the last successful run. Then every deployment,
also an unchanged one, applies it once more in the background, without waiting
for readiness, provided that it has succeeded. This repairs changes made behind
the publisher's back. At boot the publisher starts in the background and
skips an unchanged declaration. A run that ends because the API is unavailable
is repeated, with growing pauses.

So is a run that misses what
[bootstrap](../kubernetes-bootstrap/README.md#the-administration-role) installs
for the declaration, such as a new namespace, its admission policy or the
publisher's rights. That run stops before it changes anything and does not
fail the deployment. Its repetition, which waits for readiness with `wait`,
applies the declaration once bootstrap's machine is deployed, often later in the
same deployment. Deploy them together in any order.

To apply at once, also after a failed run:

```sh
systemctl reload-or-restart publish-<role-id>
```

To move the publisher, stop the old one and bring its
[data directory](../systemd/README.md#data-directories-of-modular-services) to
the new machine. It holds the record of the last successful run. A previous
value does not move: the new machine publishes the current one in its place.

With [telemetry](../telemetry/README.md), the publisher reports the last
application and background repair separately and counts runs and CPU seconds
for each. Compare `idr_kubernetes_state_run_requests`
(reads, dry runs and writes) with `idr_kubernetes_state_run_objects` (declared,
created, changed and removed). It alerts after 15 minutes without success
following a failure or a wait for bootstrap or images. Even a successful run
alerts if it used over ten CPU seconds, including child processes, or a phase
took more than half of `timeout`.

### Wait and roll back

By default a deployment waits until the API has accepted all objects. With
`wait = true` it also waits until Deployments, StatefulSets, DaemonSets and
Pods are ready and Jobs are complete. It does not wait for the Pods of the update
strategy `OnDelete` to take a change, which they do once you delete them.

If this fails, the publisher applies the last successful declaration once and
still reports the failure. New objects of the failed declaration stay until the
next deployment. Changes that the applications made to their data stay.
Retirements are not reversed.

When a replica has already rotated a Secret, the others can recognize the
same release. To let each replica roll back after the old value has left
the cluster, keep it with `previousOf` as in the first example.

If the new Pods wait only for images that their workers have not imported, as
in a [preloaded release](../containerd-images/README.md#release-and-roll-back)
whose workers are deployed later, the run stops without a rollback and does not
fail the deployment. Like a run that waits for bootstrap, it is repeated until
the rollout has finished. A release that also changes a credential fails as
above instead, unless the declaration already kept its former value with
`previousOf`, as in the [first example](#a-declaration).

The former value is kept for a day unless `retainFor` says otherwise. Change the
credential again only once the rollout has finished. After that day the rollout
can still finish, but a failure no longer brings back the last successful
declaration.

Without `wait`, partial changes stay in the cluster. When deploy-rs returns the
machine to its previous configuration, that deployment applies the previous
declaration again and removes the stateless objects that the failed one added.

`timeout`, 180 seconds by default, applies separately to the wait for a run
that is still going, the checks, the application and the rollback. With `wait`
these can take twelve minutes together. Allow another `timeout` for the
announcement with `retryToken`. IDR raises the machine's
[activation timeout](../../docs/deployment.md#connection-settings-and-timeouts)
to cover these waits. If the publisher waits for local workers to return from
a drain, IDR adds its time to the drain's.

With `retryToken = true` on a namespace, every deployment tells controllers there
to retry a paused rollout, even if nothing else changed. The
[Pod mesh](../kubernetes-pod-mesh/README.md) uses this for credential rotation.

### Apply with a command

The same declaration builds a command for a CI runner or a developer's machine.
Give it an API address and credential files that exist there. A
[certificate of `idr.secrets`](../kubernetes-pki/README.md#administrator-access) for
the publisher's user serves.

```nix
# In a flake module
top: {...}: {
  perSystem = {pkgs, ...}: let
    cluster = top.inputs.idr.lib.kubernetesState pkgs ({lib, ...}: {
      imports = [./cluster.nix];
      secrets.web-token = lib.mkForce {path = "/run/credentials/web-token";};
      secrets.web-token-previous = lib.mkForce {path = "/run/credentials/web-token-previous";};
      api = {
        server = "https://api.example.com:6443";
        caFile = ./api-ca.pem;
        client = {
          cert.path = "/run/credentials/publisher.pem";
          certKey.path = "/run/credentials/publisher.key";
        };
      };
    });
  in {
    packages.bootstrap = cluster.bootstrap;
    packages.apply = cluster.command;
    packages.manifests = cluster.manifests;
  };
}
```

`nix run .#apply` checks, applies, waits and cleans up like the service. It
keeps its record in `~/.local/state/idr-kubernetes-state/`. Use either the
command or the service for a cluster. A runner keeps no previous value: give
it that file with the old value until the rollout has finished.

`manifests` holds plain files for `kubectl apply`, for declarations without
secrets. Applied that way, they are neither ordered nor cleaned up.

### Order objects

Objects are applied in waves, which are integers and default to zero. Give an
object that has to come later the annotation `idr.io/wave`, such as `"1"`.
Within a wave, Namespaces and CRDs come first. Put the backend of an admission
webhook in an earlier wave than its configuration.

To hold back the next wave until an object is usable, annotate that object with
`idr.io/wait` and the name of a condition, such as `"Available"`. This works
without `wait` too.

Cluster-wide objects, such as CRDs, go into `cluster.resources`. Grant the
publisher `get`, `create` and `patch` on them separately. They stay in the cluster
when you remove them from the declaration.

### Remove objects

The publisher removes the ConfigMaps, Secrets, ServiceAccounts, Services, Pods,
Deployments, DaemonSets, Jobs, CronJobs, Ingresses, NetworkPolicies,
PodDisruptionBudgets and HorizontalPodAutoscalers that it created and the
declaration no longer contains. It stops a Deployment before deleting it. It
removes the Pods of a DaemonSet or a finished Job, and a CronJob's finished Jobs.
A Job that still runs makes the run fail.

Everything else stays, in particular StatefulSets, PersistentVolumeClaims and
custom resources. LoadBalancer Services, objects with finalizers and workloads
whose Pods have ephemeral volumes stay too. The publisher logs the names and
UIDs of these exceptions to automatic removal. Retire such an object by its UID.

```nix
# cluster.nix
{
  namespaces.shop.retire = [{
    apiVersion = "v1";
    kind = "PersistentVolumeClaim";
    name = "old-orders";
    uid = "f5dfb2fe-2b3b-4df5-b2db-0d817b70cd3a";
  }];
}
```

**Deleting a PersistentVolumeClaim can destroy its volume.** Check backups and
the reclaim policy first. A retired workload, a StatefulSet too, is removed with
its Pods as above, even if they have ephemeral volumes. These volumes go with
the Pods, but the claims of a StatefulSet stay until you retire them. Objects
that another kind of object owned, such as those an operator created for a
custom resource, are left running, so stop them beforehand. Delete the entry
after the retirement. Cluster-wide objects go into `cluster.retire`.

### Replacing Pods and Jobs

The publisher service recreates a declared standalone Pod after the drain
controller has evicted it to
[replace it](../kubernetes-drain/README.md#replace-single-pods). Pods that
contain secrets in their own fields or differ from the declaration are left
alone.

Every deployment creates a declared Job that no longer exists, for example after
its `ttlSecondsAfterFinished`. Make declared Jobs safe to repeat, or keep the
finished Job.

The template of an existing Job cannot change. Declare a new Job name for new
work. There is one exception, for a Job that
[Pod isolation](../kubernetes-bootstrap/README.md#isolating-pods) rejects. If
you correct its template under the same name, the publisher replaces the Job
when it was created suspended and has never been resumed or edited, so that no
task can have run. Otherwise the deployment fails and the Job stays. Check what
it has done before you declare a new one.
