# A restarted member keeps the cluster's old cookie until the coordinated
# switch. Only a digest goes into the data directory and its snapshots.
def "main prepare" [--stream: string] {
  let identity = open /run/idr-mesh/host/instance.json
  if $identity.version != 1 { error make {msg: "Unknown mesh instance name format."} }
  let node = $"rabbit@($identity.state)"
  $"RABBITMQ_NODENAME=($node)" | save --force ($env.HOME | path join node.env)
  if "IDR_RABBITMQ_PEERS" in $env {
    let peer = seed $node
    $peer | save --force ($env.HOME | path join seed)
    # Remember the join across a crash between starting the broker and
    # applying definitions. Returning members must respect manual drains.
    if "IDR_RABBITMQ_GROW_STREAMS" in $env and $peer != $node and not ($env.RABBITMQ_MNESIA_BASE | path join $node | path exists) {
      let pending = $env.RABBITMQ_MNESIA_BASE | path join idr-grow.json
      {version: 1, node: $node} | to json | save --force $"($pending).new"
      mv --force $"($pending).new" $pending
    }
  }
  if $stream != null {
    $"($identity.state).($stream).mesh" | save --force $"($env.HOME)/stream-host"
  }
  let cookies = open --raw $env.IDR_COOKIES | lines | each { str trim } | where {|s| $s != ""}
  let marker = $"($env.RABBITMQ_MNESIA_BASE)/idr-cookie.json"
  let committed = if ($marker | path exists) {
    let state = open $marker
    if $state.version != 1 { error make {msg: "Unknown RabbitMQ cookie state version."} }
    $state.sha256 == ($cookies.0 | hash sha256)
  } else { false }
  let active = if $committed { $cookies.0 } else { $cookies | last }
  $active | save --force $"($env.HOME)/.erlang.cookie"
}

# Only the first registered member can form the cluster. A fresh member
# waits for a serving peer, even after the original seed has been retired.
# A returning node recovers from disk without waiting for a ready peer.
def seed [node: string] {
  let returning = $env.RABBITMQ_MNESIA_BASE | path join $node | path exists
  loop {
    let peers = open $env.IDR_RABBITMQ_PEERS
    if $peers.version != 1 { error make {msg: "Unknown mesh peers format."} }
    let ready = $peers.instances | each {|peer| $peer.name? } | sort
    if ($ready | is-not-empty) { return $"rabbit@($ready.0)" }
    if ($env.IDR_RABBITMQ_BOOTSTRAP | path exists) {
      let first = open $env.IDR_RABBITMQ_BOOTSTRAP
      if $first.version != 1 { error make {msg: "Unknown mesh bootstrap format."} }
      let founder = $"rabbit@($first.value)"
      if $founder == $node or $returning { return $founder }
    }
    sleep 1sec
  }
}

def "main reload" [rotate: path] {
  ^rabbitmqctl eval_file $rotate
  ^rabbitmqctl eval "ssl:clear_pem_cache()."
}

def main [] {}
