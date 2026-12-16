def --wrapped main [base: string, client: string, check: string, ...args: string] {
  let saved = open $"($base)/owner.json"
  if $saved.node?.identityFile? != null {
    let node = open --raw $saved.node.identityFile | from json --strict
    if $node != ($saved.node | reject identityFile server) {
      error make {msg: "Keep the outgoing worker identity file unchanged through the drain"}
    }
  }
  let run = $"($base)/run"
  let queue = $"($run)/deleteQueue"
  if ($queue | path exists) and (ls -a $queue | where {|file| ($file.name | path basename) != 'lockfile'} | is-not-empty) {
    error make {msg: "Wait for Cilium to process queued CNI deletions"}
  }
  let answer = ^$client -H $"unix://($run)/cilium.sock" endpoint list -o json | complete
  if $answer.exit_code == 0 {
    let endpoints = $answer.stdout | from json
    if ($endpoints | any {|ep| ($ep.status.external-identifiers.cni-attachment-id? | is-not-empty)}) {
      error make {msg: "Drain Cilium endpoints before switching"}
    }
  } else {
    # An agent that never became ready serves no socket. Cilium keeps each
    # endpoint in a directory that starts with its ID until its deletion.
    let state = $"($run)/state"
    if ($state | path exists) and (ls -a $state | any {|entry| ($entry.name | path basename) =~ '^[0-9]'}) {
      error make {msg: $answer.stderr}
    }
  }
  ^$check ...$args
}
