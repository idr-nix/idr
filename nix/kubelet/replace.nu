# Stops the Pods that this start of kubelet replaces or no longer declares,
# and those whose secrets changed, before kubelet reads the manifests. Kubelet
# itself gives a Pod that left its files one second to stop and can start the
# successor before the old one has exited.

def --wrapped cri [endpoint: string, ...args: string] {
  # crictl adds the timeout of a stop to its own. By default, it gives the
  # other calls two seconds.
  let result = ^crictl --config=/dev/null --timeout=2m $"--runtime-endpoint=($endpoint)" ...$args | complete
  if $result.exit_code != 0 { error make {msg: $"crictl ($args | str join ' '): ($result.stderr)"} }
  $result.stdout
}

# Errors within par-each could pass as values.
def raise [] {
  let errors = $in | compact
  if ($errors | is-not-empty) { error make {msg: ($errors | str join "\n")} }
}

def changed [secret: record] {
  if not ($secret.path | path exists) { return true }
  let same = (^cmp --silent $secret.source $secret.path | complete).exit_code == 0
  not $same or (^stat --format=%u:%a $secret.path | str trim) != $"($secret.user):400"
}

def stop [endpoint: string, sandbox: record, running: list<any>] {
  # Stopping a sandbox kills its containers without a grace period.
  let containers = $running | where podSandboxId == $sandbox.id
  $containers | par-each --threads ($containers | length) {|container|
    let grace = $container.annotations? | default {} | get --optional "io.kubernetes.pod.terminationGracePeriod" | default "30"
    try { cri $endpoint stop --timeout $grace $container.id | ignore } catch {|error| $error.msg }
  } | raise
  cri $endpoint stopp $sandbox.id | ignore
  cri $endpoint rmp $sandbox.id | ignore
}

# The service cgroup includes crictl and its other children. Kubelet itself
# starts after this step and the Pods run in separate cgroups.
def cpu-usec [] {
  try {
    let group = open --raw /proc/self/cgroup | lines | where {|line| $line | str starts-with "0::/" } | first | str substring 3..
    open --raw $"/sys/fs/cgroup($group)/cpu.stat" | lines | parse "usage_usec {usec}" | get 0.usec | into int
  }
}

def main [file: path] {
  let start = date now
  let before = cpu-usec
  let config = open --raw $file | from json
  let endpoint = $config.endpoint
  let plan = open --raw $config.plan | from json
  let mounted = $plan | each { get secrets } | flatten
  let secrets = $config.secrets | where {|secret| $secret.name in $mounted }
  let missing = $secrets | where {|secret| ($secret.source | path expand | path type) != "file" } | each { get source }
  if ($missing | is-not-empty) { error make {msg: $"Missing secret files: ($missing | str join ', ')"} }
  ^install -d -m 0700 $config.directory
  let changed = $secrets | where {|secret| changed $secret }
    | insert next {|secret| $config.directory | path join $".($secret.name).next" }
  # A read or write failure must leave the previous Pods running.
  for secret in $changed {
    ^install -T -m 0400 -o ($secret.user | into string) -g 0 $secret.source $secret.next
  }
  let names = $changed | each { get name }
  let declared = $plan | each { get uid }
  let keep = $plan | where {|pod| not ($pod.secrets | any {|name| $name in $names }) } | each { get uid }
  let stale = cri $endpoint pods -o json | from json | get --optional items | default []
    | where {|sandbox| $sandbox.metadata.uid not-in $keep }
  let stopping = date now
  if ($stale | is-not-empty) {
    let running = cri $endpoint ps -o json | from json | get --optional containers | default []
    $stale | par-each --threads ($stale | length) {|sandbox|
      let start = date now
      try {
        stop $endpoint $sandbox $running
        let reason = if $sandbox.metadata.uid in $declared { "a secret is new or changed" } else { "its manifest changed or is gone" }
        print $"Stopped Pod ($sandbox.metadata.name) in ((date now) - $start): ($reason)"
        null
      } catch {|error| $"Pod ($sandbox.metadata.name): ($error.msg)" }
    } | raise
  }
  let stopped = date now
  # Only once no Pod uses the previous content, so that a start that failed
  # before this point stops the same Pods again.
  for secret in $changed {
    ^mv -fT $secret.next $secret.path
  }
  for entry in (ls --all --short-names $config.directory) {
    if $entry.name not-in $mounted { ^rm -f ($config.directory | path join $entry.name) }
  }
  try {
    let after = cpu-usec
    print ({
      event: "idr-local-pods"
      declared: ($declared | length)
      stopped: ($stale | length)
      secrets_changed: ($names | length)
      seconds: (((date now) - $start) / 1sec)
      stop_seconds: (($stopped - $stopping) / 1sec)
      cpu: (if $before != null and $after != null { ($after - $before) / 1_000_000 })
    } | to json --raw)
  }
}
