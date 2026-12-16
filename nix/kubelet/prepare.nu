# Kubelet checks every supported controller visible at the cgroup v2 root.
# Delegate does not propagate hugetlb. Visit only ancestors of our slice,
# including the system slice when the worker is nested under it. With a
# cgroupfs root, such as the cgroup of the runtime and its Pods, enable them
# down to that cgroup itself.
def controllers [root: any] {
  mut dir = "/sys/fs/cgroup"
  let required = (open --raw /sys/fs/cgroup/cgroup.controllers | str trim | split row " "
    | where {|c| $c in [cpu cpuset memory hugetlb pids] })
  let path = if $root != null { $root } else {
    open --raw /proc/self/cgroup | lines | where {|l| ($l | str starts-with "0::/") } | first | str substring 3..
  }
  let current = ($path | str substring 1.. | split row "/")
  for part in $current {
    if $root == null and not ($part | str ends-with ".slice") { break }
    let control = ($dir | path join "cgroup.subtree_control")
    let enabled = (open --raw $control | str trim | split row " ")
    let missing = ($required | where {|c| $c not-in $enabled })
    if ($missing | is-not-empty) {
      $missing | each {|c| $"+($c)" } | str join " " | save --raw --force $control
    }
    $dir = ($dir | path join $part)
  }
}

def cpus [list: string] {
  $list | str trim | split row "," | where {|r| $r != "" } | each {|r|
    let bounds = $r | split row "-" | each { into int }
    ($bounds | last) - ($bounds | first) + 1
  } | math sum
}

# Kubelet offers the machine's capacity. What the slices around it withhold
# joins the system reservation, so that its allocatable resources fit them.
def withheld [derive: record] {
  let slices = open --raw /proc/self/cgroup | lines | where {|l| $l | str starts-with "0::/" } | first
    | str substring 4.. | split row "/" | take while {|part| $part | str ends-with ".slice" }
  let cgroups = $slices | enumerate | each {|e| ["/sys/fs/cgroup" ...($slices | first ($e.index + 1))] | path join }
  let limits = {|file|
    $cgroups | each {|c| $c | path join $file } | where {|f| $f | path exists } | each {|f| open --raw $f | str trim }
  }
  let memory = if $derive.memory {
    let total = (open --raw /proc/meminfo | lines | where {|l| $l | str starts-with "MemTotal:" } | first
      | split row --regex '\s+' | get 1 | into int) * 1024
    let bound = do $limits memory.max | where {|v| $v != "max" } | each { into int } | append $total | math min
    $total - $bound
  } else { 0 }
  let cpu = if $derive.cpu {
    let total = (cpus (open --raw /sys/devices/system/cpu/online)) * 1000
    let quotas = do $limits cpu.max | each { split row " " } | where {|q| $q.0 != "max" }
      | each {|q| ($q.0 | into int) * 1000 // ($q.1 | into int) }
    let allowed = $cgroups | last 1 | each { path join cpuset.cpus.effective } | where { path exists }
      | each {|f| (cpus (open --raw $f)) * 1000 }
    $total - ($quotas | append $allowed | append $total | math min)
  } else { 0 }
  {cpu: ([$cpu 0] | math max), memory: ([$memory 0] | math max)}
}

# The budget and the slices' share both reach kubelet as its system
# reservation, which kubelet takes only as a whole from the command line.
def reservations [config: record, base: string] {
  let extra = withheld $config.derive
  let derived = $extra.cpu > 0 or $extra.memory > 0
  let budget = $config.budget
  if $budget == null and not $derived { return [] }
  let directory = if $budget == null { "" } else { $budget.directory }
  let required = if $budget == null { [] } else { $budget.required }
  let additions = if $derived {
    print --stderr $"Reserving ($extra.cpu)m CPU and ($extra.memory) bytes of memory that the slices withhold from kubelet"
    [--print-system-reserved $"--add-cpu-millis=($extra.cpu)" $"--add-memory-bytes=($extra.memory)"]
  } else { [] }
  let reserved = ^$config.checker ...$config.checkerFlags ...$additions $base $directory ...$required | str trim
  if $derived { [$"--system-reserved=($reserved)"] } else { [] }
}

def identity [file: path] {
  let info = (ls --long --directory $file | first)
  if $info.type != "file" or $info.user != "root" or $info.mode not-in ["rw-------" "r--------"] {
    error make {msg: "Expected a private root-owned kubelet identity file"}
  }
  let node = open --raw $file | from json --strict
  if ($node | columns | sort) != [nodeIPs nodeName version] or ($node.version | describe) != "int" or $node.version != 1 {
    error make {msg: "Expected version 1 of the worker identity"}
  }
  if ($node.nodeName | str length) > 63 or $node.nodeName !~ '^[a-z0-9]([a-z0-9-]*[a-z0-9])?[.][a-f0-9]{12}[.]mesh$' {
    error make {msg: "Invalid mesh Node name"}
  }
  let ips = $node.nodeIPs
  if ($ips | describe) != "list<string>" or ($ips | length) not-in [1 2] {
    error make {msg: "Expected one or two worker addresses"}
  }
  # Kubelet tolerates invalid --node-ip elements. Require the actual
  # transport addresses before allowing it to register or select a bind IP.
  let families = $ips | each {|addr|
    if $addr !~ '^([0-9]{1,3}([.][0-9]{1,3}){3}|[0-9a-fA-F:]*:[0-9a-fA-F:]+)$' {
      error make {msg: "Invalid worker address"}
    }
    ^ip -j address show to $addr scope global | from json | get addr_info | flatten | get family | first
  }
  if ($families | uniq | length) != ($ips | length) {
    error make {msg: "Expected an assigned worker address per family"}
  }
  $node
}

# The worker prepares an empty pods/ for its slot views before kubelet's
# first start. Anything else in the root belongs to an earlier identity.
def kubelet-data [root: path] {
  ls --all $root | any {|entry|
    (($entry.name | path basename) != "pods") or $entry.type != "dir" or (ls --all $entry.name | is-not-empty)
  }
}

# The kubelet that maintenance has selected, which can be older than this
# configuration's own one.
def selection [file: path] {
  let program = open $file
  if $program.version != 1 { error make {msg: "Expected version 1 of the selected kubelet"} }
  $program.command
}

# Runs a command that takes the selected kubelet as its last arguments.
def --wrapped "main selected" [file: path, ...command: string] {
  exec ($command | first) ...($command | skip 1) ...(selection $file)
}

def --wrapped main [file: path, ...prefix: string] {
  let config = open $file
  let command = $prefix ++ (if $config.selected == null { [] } else { selection $config.selected })
  let cri = [--config=/dev/null $"--runtime-endpoint=($config.endpoint)"]
  # RuntimeConfig takes precedence over the configured cgroup driver.
  let driver = (^crictl ...$cri runtime-config | str trim)
  if ($driver | str lowercase) !~ $'cgroup driver:\s+($config.driver)$' {
    error make {msg: $"The kubelet needs a CRI using ($config.driver) cgroups, got ($driver)"}
  }
  # Kubelet does not start with a CPU or memory manager policy that its
  # checkpoints contradict. Without running containers they hold no
  # assignment. After a reboot the runtime still lists the old sandboxes.
  if (^crictl ...$cri ps --quiet | str trim | is-empty) {
    rm --force ($config.root | path join cpu_manager_state) ($config.root | path join memory_manager_state)
  }

  # Kubelet removes unrecognised entries during Pod log garbage collection.
  let logs = $config.podLogsDir
  if ($logs | path exists) {
    for entry in (ls --all $logs) {
      if $entry.type != "dir" or ($entry.name | path basename) !~ '^[^_]+_[^_]+_[^_]+$' {
        error make {msg: $"Expected a dedicated Pod log directory, found ($entry.name)"}
      }
    }
  }

  controllers $config.cgroupRoot
  let base = if $config.bind != null { $config.bind.template } else {
    $command | where {|arg| $arg | str starts-with "--config=" } | first | str substring 9..
  }
  let reserved = reservations $config $base

  # The per-name directory also records which identity owns preissued
  # workers' state, even when kubelet never saves a certificate itself.
  let node = if $config.identityFile != null { identity $config.identityFile }
  let certs = if $node == null { $config.certDir } else { $config.pki | path join $node.nodeName }
  mkdir $config.pki
  let previous = ls --all $config.pki
  if ($previous | any {|entry| $entry.name != $certs or $entry.type != "dir" }) or (
    ($node != null or ($certs | path basename | str starts-with "_local.")) and ($previous | is-empty) and (kubelet-data $config.root)
  ) {
    error make {msg: "Worker identity does not match persistent kubelet state"}
  }
  mkdir $certs
  # Kubelet rotates its certificates here, as the worker's root in a user namespace.
  ^chown --no-dereference --reference $config.pki $certs
  let program = $command | first
  let args = ($command | skip 1) ++ $reserved
  if $node == null { exec $program ...$args }
  # Keep kubelet's own symlink targets on persistent storage across reboots.
  ^ln -sfnT $certs $config.certDir
  if $config.bind != null {
    open $config.bind.template | update address $node.nodeIPs.0 | to json --raw | save --force $config.bind.output
  }
  exec $program ...$args $"--hostname-override=($node.nodeName)" $"--node-ip=($node.nodeIPs | str join ',')" $"--cert-dir=($certs)"
}
