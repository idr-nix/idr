def --wrapped query [program: path, ...args: string] {
  let result = (^$program ...$args | complete)
  if $result.exit_code != 0 { error make {msg: $"($program) ($args | str join ' '): ($result.stderr)"} }
  $result.stdout | lines
}

def --wrapped main [ctr: path, socket: path, crictl: string, ...admission: string] {
  if ($admission | is-not-empty) {
    query ($admission | first) ...($admission | skip) | ignore
  }
  if $crictl != "-" {
    let pods = (query $crictl --config=/dev/null $"--runtime-endpoint=unix://($socket)" pods -q)
    if ($pods | is-not-empty) { error make {msg: "Drain CRI sandboxes"} }
  }
  for ns in (query $ctr -a $socket namespaces ls -q) {
    let args = [-a $socket -n $ns]
    if (query $ctr ...$args tasks ls -q | is-not-empty) {
      error make {msg: $"Drain tasks in namespace ($ns)"}
    }
    # The sandbox store is separate from tasks and has no quiet listing.
    let records = (query $ctr ...$args sandboxes ls)
    if ($records | length) != 1 or ($records.0 !~ '^ID\s+CREATED\s+RUNTIME\s*$') {
      error make {msg: $"Check and remove sandbox records in namespace ($ns)"}
    }
    let restarting = 'labels."containerd.io/restart.status"==running,labels."containerd.io/restart.policy"!=no'
    if (query $ctr ...$args containers ls -q $restarting | is-not-empty) {
      error make {msg: $"Disable automatic task restarts in namespace ($ns)"}
    }
  }
}
