# Host paths for the files the mesh shares with a workload and its jobs.
# See IDR.Mesh.Sharing.
{lib}: rec {
  identity = service: "${lib.replaceStrings [":"] ["-"] service.ipv6Prefix}-${service.id}";
  shared = name: service: "/var/lib/idr-mesh/shared/${name}/${identity service}";
}
