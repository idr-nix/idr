# Passes while the Pods' cgroup of a worker holds no process but its holder
# and the runtime daemon, which drains its own work.
def children [group: path] {
  ls --full-paths $group | where type == dir | get name
}

def members [group: path] {
  let own = (open --raw ($group | path join cgroup.procs) | lines)
  # A threaded domain lists all its processes itself.
  if (open --raw ($group | path join cgroup.type) | str trim) == "domain threaded" { return $own }
  children $group | each {|child| members $child } | flatten | prepend $own
}

def main [group: path, runtime: string] {
  # The kernel removes no cgroup that still holds a process.
  if not ($group | path exists) { return }
  let daemon = (^systemctl show --value --property=MainPID $runtime | str trim)
  let holder = ($group | path join holder)
  let pids = (children $group | where $it != $holder | each {|child| members $child } | flatten
    | prepend (open --raw ($group | path join cgroup.procs) | lines))
  for pid in $pids {
    if $pid != $daemon and ($"/proc/($pid)" | path exists) {
      error make {msg: $"Drain surviving processes before switching. PID ($pid) remains in ($group)"}
    }
  }
}
