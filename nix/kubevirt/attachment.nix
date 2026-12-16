# A CEL condition on the Pods that KubeVirt's controller creates to attach
# hotplugged file system volumes, after the API server added its defaults.
# They have no setting for an account. The same controller also creates
# launchers and exporters, whose shape differs.
{lib}:
lib.concatStringsSep " && " [
  ''has(object.metadata.generateName) && object.metadata.generateName == "hp-volume-"''
  ''has(object.metadata.ownerReferences) && object.metadata.ownerReferences.size() == 1''
  ''object.metadata.ownerReferences.all(o, o.apiVersion == "v1" && o.kind == "Pod" && has(o.controller) && o.controller && o.name.startsWith("virt-launcher-"))''
  ''(!has(object.spec.serviceAccountName) || object.spec.serviceAccountName in ["", "default"])''
  ''(!has(object.spec.hostNetwork) || !object.spec.hostNetwork) && (!has(object.spec.hostPID) || !object.spec.hostPID) && (!has(object.spec.hostIPC) || !object.spec.hostIPC)''
  ''(!has(object.spec.initContainers) || object.spec.initContainers.size() == 0) && (!has(object.spec.ephemeralContainers) || object.spec.ephemeralContainers.size() == 0)''
  ''object.spec.containers.size() == 1''
  ("object.spec.containers.all(c, "
    + lib.concatStringsSep " && " [
      ''c.name == "hotplug-disk" && (!has(c.args) || c.args.size() == 0)''
      ''has(c.command) && c.command in [["/bin/sh", "-c", "/usr/bin/container-disk --copy-path /path/hp"], ["/bin/bash", "-c", "exit", "0"]]''
      ''(!has(c.volumeDevices) || c.volumeDevices.size() == 0)''
      ''has(c.securityContext) && has(c.securityContext.runAsNonRoot) && c.securityContext.runAsNonRoot && has(c.securityContext.runAsUser) && c.securityContext.runAsUser == 107''
      ''has(c.securityContext.allowPrivilegeEscalation) && !c.securityContext.allowPrivilegeEscalation && (!has(c.securityContext.privileged) || !c.securityContext.privileged)''
      ''has(c.securityContext.capabilities) && has(c.securityContext.capabilities.drop) && "ALL" in c.securityContext.capabilities.drop && (!has(c.securityContext.capabilities.add) || c.securityContext.capabilities.add.size() == 0)''
    ]
    + ")")
  ''(!has(object.spec.volumes) || object.spec.volumes.all(v, has(v.persistentVolumeClaim) || has(v.emptyDir) || (has(v.projected) && v.name.startsWith("kube-api-access-"))))''
]
