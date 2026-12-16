# The timer and a deployment take the same lock. Both can open it on a
# read-only /run if tmpfiles creates it before the first run.
{
  lib,
  pkgs,
}: kind: names: let
  path = name: "/run/idr-etcd-${kind}-${name}.lock";
in {
  files = map (name: "f ${path name} 0600 root root -") names;
  command = name: [(lib.getExe' pkgs.util-linux "flock") (path name)];
}
