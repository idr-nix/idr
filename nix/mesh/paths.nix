# Host paths for the files the mesh shares with a workload and its jobs.
# See IDR.Mesh.Sharing.
{lib}: rec {
  identity = service: "${lib.replaceStrings [":"] ["-"] service.ipv6Prefix}-${service.id}";
  shared = name: service: "/var/lib/idr-mesh/shared/${name}/${identity service}";
  nameFile = name: instanceName: dataDir:
    if (instanceName.path or null) != null
    then toString instanceName.path
    else if lib.isAttrs instanceName && dataDir != null
    then "${dataDir}/instance-name.json"
    else "/var/lib/idr-mesh-names/${name}.json";
}
