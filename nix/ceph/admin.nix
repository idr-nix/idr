# `idr-ceph <service> <program> ...`: one of Ceph's programs as the cluster's
# administrator, on a machine with monitors, in the cluster's network.
{
  lib,
  writers,
  ceph,
  util-linux,
}:
writers.writeNuBin "idr-ceph" {
  makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [ceph util-linux])];
} ''
  # Run a Ceph program, such as `ceph`, `rbd`, `rados` or `radosgw-admin`,
  # as the administrator of the cluster that the service belongs to.
  def --wrapped main [
    service: string # The cluster's service on this machine, as in system.services.
    program: string # The program.
    ...arguments: string # The program's arguments.
  ] {
    let keyring = $"/run/idr-secrets/svc-($service)--admin-keyring"
    if not ($keyring | path exists) {
      error make {msg: $"($service) has no administrator's keyring here: run this on a machine with the cluster's monitors."}
    }
    exec nsenter $"--net=/run/idr-mesh-netns/($service)/namespace" $program "-c" $"/run/idr-ceph-($service)/ceph.conf" "--name" "client.admin" "--keyring" $keyring ...$arguments
  }
''
