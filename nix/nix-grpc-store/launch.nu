# Starts nix-grpc-daemon, as the workload's main process, with what only the
# machine knows when it starts: the machine's name, for the worker's name, and
# the workload's own mesh address, at which a balancer reaches the builder.
# It waits for the certificates that the daemon trusts, which it reads only
# when it starts: without them, it ends, and systemd starts it again.

# An IPv6 address of 32 hex digits as RFC 5952 writes it, as inet_ntop does,
# and so as Envoy names the builder's host: without leading zeros, and the
# longest run of two or more zero groups as ::.
def canonical [hex: string] {
  let groups = $hex | split chars | chunks 4 | each {|digits|
    let trimmed = $digits | str join | str lowercase | str trim --left --char '0'
    if $trimmed == "" { "0" } else { $trimmed }
  }
  mut best = {start: -1, length: 0}
  mut run = {start: -1, length: 0}
  for i in 0..7 {
    if ($groups | get $i) == "0" {
      $run = if $run.start == -1 { {start: $i, length: 1} } else { $run | update length ($run.length + 1) }
      if $run.length > $best.length { $best = $run }
    } else {
      $run = {start: -1, length: 0}
    }
  }
  if $best.length < 2 { return ($groups | str join ":") }
  let head = $groups | take $best.start | str join ":"
  let tail = $groups | skip ($best.start + $best.length) | str join ":"
  $"($head)::($tail)"
}

# The global IPv6 addresses of the interface, from the kernel's list, which
# needs no netlink socket.
def mesh-address [interface: string] {
  open /proc/net/if_inet6
  | lines
  | split column --regex '\s+' address index prefix scope flags name
  | where name == $interface and scope == "00" and prefix == "80"
  | each {|row| canonical $row.address }
}

def main [settings: path] {
  let configured = open $settings
  let missing = $configured.trusts | where {|file| not ($file | path exists) }
  if not ($missing | is-empty) {
    print --stderr $"Waiting for the trusted certificates ($missing | str join ', '), which the mesh has not given yet."
    exit 1
  }
  mut arguments = $configured.arguments
  if $configured.nameWorker {
    let host = open /proc/sys/kernel/hostname | str trim
    $arguments = $arguments ++ ["--worker-name" $"($host)-($configured.unit)"]
  }
  if $configured.advertise != null {
    let addresses = mesh-address "idr-mesh"
    if ($addresses | length) != 1 {
      error make {msg: $"The workload has ($addresses | length) mesh addresses, not one: no address to tell the scheduler."}
    }
    $arguments = $arguments ++ ["--advertise" $"[($addresses | first)]:($configured.advertise)"]
  }
  exec $configured.program ...$arguments
}
