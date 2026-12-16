let started = date now
let address_deadline = $started + 30sec

# The first switch creates this file for the rest of the boot. Before
# then a local bootstrap candidate may itself be waiting for multi-user.
def enrollment-deadline [seconds: int] {
  let limit = $started + $seconds * 1sec
  if ("/run/nixos/switch-to-configuration.lock" | path exists) { $limit } else { [$limit $address_deadline] | math min }
}

def publish [path: path, value: record] {
  let temp = mktemp --tmpdir-path ($path | path dirname) idr-node.XXXXXXXX
  $value | to json --raw | save --force --raw $temp
  mv --force $temp $path
}

def one [device: string, query: closure] {
  loop {
    let ips = do $query | each {|row| $row.addr_info } | flatten | where {|a|
      $a.local? != null and $a.tentative? != true and $a.deprecated? != true and $a.dadfailed? != true
    }
    if ($ips | length) == 1 { return $ips.0.local }
    if ($ips | is-not-empty) { error make {msg: $"Ambiguous node address on ($device)"} }
    if (date now) >= $address_deadline { error make {msg: $"No usable node address on ($device)"} }
    print --stderr $"Waiting for an address on ($device)"
    sleep 2sec
  }
}

def physical [cfg: record] {
  let ns = $cfg.namespace | default "/proc/1/ns/net"
  one $cfg.device {||
    ^nsenter $"--net=($ns)" -- ip -j -4 address show scope global | from json | where ifname == $cfg.device
  }
}

def mesh []: record -> string {
  let cfg = $in
  one idr-mesh {|| ^ip -j -6 address show to $cfg.subnet scope global | from json | where ifname == idr-mesh }
}

# The registrar can see our tunnel before it sees our named registration.
# Its refusal is indistinguishable from a permanent denial. Limit the
# retry window and keep all local identity checks outside it.
def prepare [command: list, timeout: int] {
  let deadline = enrollment-deadline $timeout
  loop {
    let result = ^($command.0) ...($command | skip) | complete
    if $result.exit_code == 0 { return ($result.stdout | from json --strict) }
    print --stderr --no-newline $result.stderr
    if $result.exit_code != 1 or (date now) >= $deadline { exit $result.exit_code }
    sleep 2sec
  }
}

def assigned [cfg: record, name: string, fabric: any] {
  if not $cfg.physical { $cfg | mesh | ignore }
  let extra = if $cfg.physical { [--physical-ip $fabric] } else { [] }
  let value = prepare ($cfg.prepare ++ $extra) $cfg.enrollmentTimeout
  if ($value | columns | sort) != [nodeIPs nodeName version] or $value.version != 1 or $value.nodeName != $name or (
    ($value.nodeIPs | describe) != "list<string>"
  ) {
    error make {msg: $"Invalid assignment for ($name)"}
  }
  if $cfg.physical {
    if $value.nodeIPs != [$fabric] { error make {msg: "Enrollment returned a foreign fabric IP"} }
  } else {
    let v6 = $cfg | mesh
    if not $cfg.ipv4 and $value.nodeIPs == [$v6] { return [$v6] }
    if not $cfg.ipv4 or ($value.nodeIPs | length) != 2 or $v6 not-in $value.nodeIPs {
      error make {msg: "Enrollment returned a stale mesh IP"}
    }
    let v4 = $value.nodeIPs | where {|ip| $ip != $v6} | first
    if $v4 !~ '^[0-9]{1,3}([.][0-9]{1,3}){3}$' or $v4 =~ '^(0|127|169\.254|22[4-9]|23[0-9]|24[0-9]|25[0-5])\.' {
      error make {msg: "Invalid IPv4 assignment"}
    }
    # A separate device keeps IDR's local link addresses and routes intact.
    let link = ^ip -j -d link show dev idr-node4 | complete
    if $link.exit_code != 0 {
      ^ip link add idr-node4 type dummy
    } else if ($link.stdout | from json | first | get linkinfo.info_kind) != 'dummy' {
      error make {msg: "idr-node4 already in use"}
    }
    ^ip link set idr-node4 up
    let existing = ^ip -j -4 address show dev idr-node4 scope global | from json
    if ($existing | is-empty) {
      if (^ip -j -4 address show to $v4 | from json | is-not-empty) {
        error make {msg: $"Allocated worker IP ($v4) already in use"}
      }
      ^ip address add $"($v4)/32" dev idr-node4
    }
    if (one idr-node4 {|| ^ip -j -4 address show dev idr-node4 scope global | from json }) != $v4 {
      error make {msg: "Unexpected change of assigned worker IPv4"}
    }
  }
  $value.nodeIPs
}

# Renewal publishes the token atomically after kubelet registers. Leave
# validation of a present file to the normal agent checks.
def "main agent" [timeout: int, token: path] {
  if ($token | path exists) { return }
  let deadline = enrollment-deadline $timeout
  print --stderr $"Waiting for the Cilium agent token at ($token)"
  while not ($token | path exists) {
    if (date now) >= $deadline { error make {msg: $"Missing Cilium agent token at ($token)"} }
    sleep 2sec
  }
}

def main [file: path] {
  let cfg = open $file
  let label = open /run/idr-mesh/host/instance.json
  if $label.version != 1 or $label.state !~ '\A[a-z0-9]([a-z0-9-]{0,43}[a-z0-9])?\z' or (
    $cfg.instance != null and $cfg.instance != $label.state
  ) {
    error make {msg: "Wrong mesh instance for this worker"}
  }
  let name = $"($label.state).($cfg.id).mesh"
  let owner = {version: 1, cluster: $cfg.cluster, nodeName: $name}
  let key = $cfg.state | path join owner.json
  if ($key | path exists) {
    if (open $key) != $owner { error make {msg: "Worker storage belongs to a different cluster or Node"} }
  } else {
    publish $key $owner
    ^sync -f $key
  }
  let fabric = if $cfg.physical { physical $cfg }
  let path = $cfg.identityFile
  let previous = if ($path | path exists) { open --raw $path | from json --strict }
  if $previous != null {
    if $previous.version != 1 or $previous.nodeName != $name {
      error make {msg: "Retire the previous worker before changing its identity"}
    }
    if $cfg.physical and $previous.nodeIPs != [$fabric] {
      ^($cfg.closedCheck.0) ...($cfg.closedCheck | skip)
    }
  }
  let ips = if ($cfg.prepare | is-not-empty) {
    assigned $cfg $name $fabric
  } else if $cfg.physical {
    [$fabric]
  } else {
    let v6 = $cfg | mesh
    if $cfg.address == null {
      [$v6]
    } else {
      let local = one idr-local {|| ^ip -j -4 address show dev idr-local to $cfg.address scope global | from json }
      if $local != $cfg.address { error make {msg: "Wrong local IPv4"} }
      [$cfg.address $v6]
    }
  }
  let next = {version: 1, nodeName: $name, nodeIPs: $ips}
  if $previous != null {
    if $previous == $next { return }
    # The mesh can replace its own /128 without replacing the namespace.
    # Queue both consumers together. Their After= ordering holds their new
    # starts until publication, even if the old address has already gone.
    let units = [$"($cfg.cniUnit).service" $"($cfg.kubeletUnit).service"]
    if not $cfg.physical and ($previous.nodeIPs | where {|ip| $ip !~ ':'}) != ($ips | where {|ip| $ip !~ ':'}) {
      ^($cfg.closedCheck.0) ...($cfg.closedCheck | skip)
    }
    ^systemctl --no-block --job-mode=fail try-restart ...$units
  }
  publish $path $next
}
