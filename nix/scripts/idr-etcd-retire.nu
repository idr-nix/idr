const coordinator_file = path self | path dirname | path join "idr-etcd-retire.nix"
use idr-target.nu [target-arguments ssh-arguments]

# Permanently remove a host member from an existing etcd cluster. Fence its old storage first.
def main [
  cluster: string # The host cluster, as in idr.etcd.clusters.
  member: string # The member name, as in idr.etcd.name.
  --node: string # Deploy node of the coordinator, by default the project's RBAC controller.
  --force # Permit removal of a reachable member. Quorum is still required.
] {
  if $cluster !~ '^[A-Za-z0-9_.-]+$' or $member !~ '^[A-Za-z0-9_.-]+$' {
    error make {msg: "Invalid etcd cluster or member name."}
  }
  let target = nix eval --impure --json --file $coordinator_file target --argstr cluster $cluster ...(target-arguments ($node | default "")) | from json
  let arguments = ssh-arguments $target {options: ["-T"]}
  print --stderr $"Retiring ($cluster) member ($member) through ($target.coordinator)"
  let flags = if $force { ["--force"] } else { [] }
  exec ssh ...$arguments $"/etc/idr-etcd/retire-($cluster)" $"--member=($member)" ...$flags
}
