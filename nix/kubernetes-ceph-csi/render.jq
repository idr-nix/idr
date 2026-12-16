$cfg[0] as $c |

# NixOS preloads the kernel clients. Controllers perform no host mounts.
def dropVolumes($names):
  .volumes |= map(select(.name as $n | $names | index($n) == null)) |
  .containers[].volumeMounts |= map(select(.name as $n | $names | index($n) == null));

# Helm adds a required hostname term for multiple replicas. A drain
# waits for a replacement even when all remaining hosts have a replica.
def spread:
  if $c.maintenance and .hostNetwork != true and .affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution
     and ($c.settings.provisioner.affinity.podAntiAffinity == null)
     and (any(.containers[].ports[]?; .hostPort or .containerPort) | not)
  then .affinity.podAntiAffinity |= {
    preferredDuringSchedulingIgnoredDuringExecution:
      [.requiredDuringSchedulingIgnoredDuringExecution[] | {weight:100,podAffinityTerm:.}]
  }
  else . end;

# The sidecars elect a leader by hostname. Host network Pods of one Node
# share it, and two that do would both provision. Without room for a second
# one, a rollout has to stop the only replica first.
def exclusive:
  if .spec.template.spec.hostNetwork != true then . else
    {topologyKey:"kubernetes.io/hostname",labelSelector:.spec.selector} as $rule |
    .spec.template.spec.affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution |= ((. // []) + [$rule]) |
    if .spec.replicas == 1 and .spec.strategy.type == "RollingUpdate"
    then .spec.strategy.rollingUpdate.maxUnavailable = 1 else . end
  end;

# Workers with their own user namespace have the driver on their host.
# The label is absent on workers that predate it.
def hostWorkers:
  {key:"idr.io.node-restriction.kubernetes.io/isolation",operator:"NotIn",values:["userNamespace"]} as $rule |
  .affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms |=
    ((. // [{}]) | map(.matchExpressions = (.matchExpressions // []) + [$rule]));

def checkPod($account):
  .spec.template as $pod |
  if $pod.spec.serviceAccountName != $account then error("Unexpected CSI service account")
  elif $c.maintenance and $pod.metadata.annotations["idr.io/disposable-empty-dir"] != "true"
    then error("Maintenance needs disposable CSI scratch")
  elif any($pod.spec.containers[]; .imagePullPolicy == "Always" or (.image as $ref | $c.images | index($ref) == null))
    then error("Add each CSI image to the offline bundle and use IfNotPresent or Never")
  else . end;

# The publisher's scoped Roles supply the permitted credential reads.
def restrict:
  .rules |= map(select(
    (.resources - ["secrets","serviceaccounts/token","serviceaccounts","configmaps","endpoints"] == .resources)
    and (.apiGroups | index("replication.storage.openshift.io") == null)
    and ($c.snapshots or (.apiGroups | all(endswith("snapshot.storage.k8s.io") | not)))
  ));

# Without host-mode workers, nothing of the node plugin is installed.
def plugin:
  ((.kind | IN("DaemonSet","ClusterRole","ClusterRoleBinding","Role","RoleBinding")) and .metadata.name == $c.node)
  or (.kind == "ServiceAccount" and .metadata.name == $c.nodeAccount and $c.nodeAccount != $c.controllerAccount);

map(select(. != null and ($c.hostWorkers or (plugin | not))) |
  if .kind == "Secret" then error("Use kubernetes-state for secrets")
  elif .kind == "ClusterRole" and (.metadata.name == $c.node or .metadata.name == $c.controller) then restrict
  elif .kind == "Deployment" and .metadata.name == $c.controller then
    .spec.template.spec |= (
      dropVolumes(["host-dev","host-sys","lib-modules"]) | spread |
      if $c.snapshots then . else .containers |= map(select(.name != "csi-snapshotter")) end
    ) | exclusive | checkPod($c.controllerAccount)
  elif .kind == "DaemonSet" and .metadata.name == $c.node then
    .spec.template.spec |= (dropVolumes(["lib-modules"]) | hostWorkers) | checkPod($c.nodeAccount) |
    .spec.template as $pod |
    if ([$pod.spec.volumes[] | select(.hostPath) | {key:.name,value:.hostPath.path}] | from_entries) != $c.hostPaths
      then error("CSI host paths differ from the drain policy")
    elif $c.maintenance and ($pod.metadata.annotations["idr.io/daemon-maintenance"] != "true"
      or any($pod.spec.tolerations[]?; ((.key // "") | IN("", "idr.io/worker-maintenance")) and ((.effect // "") | IN("", "NoSchedule"))))
      then error("CSI must opt in and respect the worker maintenance taint")
    else . end
  else . end
) |
if any(.[]; .kind == "Deployment" and .metadata.name == $c.controller)
  and (($c.hostWorkers | not) or any(.[]; .kind == "DaemonSet" and .metadata.name == $c.node))
then {apiVersion:"v1",kind:"List",items:.}
else error("Missing CSI workloads") end
