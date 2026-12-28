# A restarted member keeps the cluster's old cookie until the coordinated
# switch. Only a digest goes into the data directory and its snapshots.
def "main prepare" [--stream: string, --local] {
  let name = if $local {
    "localhost"
  } else {
    let identity = open /run/idr-mesh/host/instance.json
    if $identity.version != 1 { error make {msg: "Unknown mesh instance name format."} }
    $identity.state
  }
  # A changed node name makes RabbitMQ start with a fresh database.
  let data = $env.RABBITMQ_MNESIA_BASE
  if not ($data | path join $"rabbit@($name)" | path exists) {
    let others = glob ($data | path join 'rabbit@*') --no-file | path basename
    if ($others | any {|dir| $dir != $"rabbit@($name)-plugins-expand" }) {
      error make {msg: $"RabbitMQ data in ($data) belongs to a different node. Keep its name and network mode."}
    }
  }
  $"RABBITMQ_NODENAME=rabbit@($name)" | save --force ($env.HOME | path join node.env)
  if $stream != null {
    $"($name).($stream).mesh" | save --force $"($env.HOME)/stream-host"
  }
  cookie | save --force $"($env.HOME)/.erlang.cookie"
}

# The main process of a cluster's member.
def "main run" [server: path] {
  let node = $env.RABBITMQ_NODENAME
  let peer = seed $node
  # Remember the join across a crash between starting the broker and
  # applying definitions. Returning members must respect manual drains.
  if "IDR_RABBITMQ_GROW_STREAMS" in $env and $peer != $node and not ($env.RABBITMQ_MNESIA_BASE | path join $node | path exists) {
    let pending = $env.RABBITMQ_MNESIA_BASE | path join idr-grow.json
    {version: 1, node: $node} | to json | save --force $"($pending).new"
    mv --force $"($pending).new" $pending
  }
  # The wait for peers can outlast a rotation.
  cookie | save --force $"($env.HOME)/.erlang.cookie"
  $peer | save --force ($env.HOME | path join seed)
  exec $server
}

def cookie [] {
  let cookies = open --raw $env.IDR_COOKIES | lines | each { str trim } | where {|s| $s != ""}
  if ($cookies | is-empty) { error make {msg: "The RabbitMQ cookie is empty."} }
  let marker = $"($env.RABBITMQ_MNESIA_BASE)/idr-cookie.json"
  let committed = if ($marker | path exists) {
    let state = open $marker
    if $state.version != 1 { error make {msg: "Unknown RabbitMQ cookie state version."} }
    $state.sha256 == ($cookies.0 | hash sha256)
  } else { false }
  if $committed { $cookies.0 } else { $cookies | last }
}

# Only the first registered member can form the cluster. A fresh member
# waits for a serving peer, even after the original seed has been retired.
# A returning node recovers from disk without waiting for a ready peer.
def seed [node: string] {
  let returning = $env.RABBITMQ_MNESIA_BASE | path join $node | path exists
  mut reported = false
  loop {
    let peers = open $env.IDR_RABBITMQ_PEERS
    if $peers.version != 1 { error make {msg: "Unknown mesh peers format."} }
    let ready = $peers.instances | each {|peer| $peer.name? } | sort
    if ($ready | is-not-empty) { return $"rabbit@($ready.0)" }
    # Without a founder's name this can also be an outage of the mesh.
    if ($env.IDR_RABBITMQ_BOOTSTRAP | path exists) {
      let first = open $env.IDR_RABBITMQ_BOOTSTRAP
      if $first.version != 1 { error make {msg: "Unknown mesh bootstrap format."} }
      let founder = $"rabbit@($first.value)"
      if $founder == $node or $returning { return $founder }
      if not $reported {
        ^systemd-notify --ready
        $reported = true
      }
    }
    sleep 1sec
  }
}

# Succeeds once the broker serves or only lacks the cluster's quorum.
def "main startup" [probe: path] {
  if not ($env.HOME | path join seed | path exists) { exit 1 }
  let result = ^rabbitmqctl eval_file $probe | complete
  if $result.exit_code != 0 or ($result.stdout | str trim) not-in ["ready" "waiting"] { exit 1 }
}

# A member that has not booted reads the current cookie before it joins, and
# its definitions unit switches the cookie after it has booted.
def "main reload" [rotate: path] {
  if "IDR_RABBITMQ_PEERS" in $env and (boot-state $env.HOME rabbitmqctl) not-in ["ready" "unreachable"] { return }
  ^rabbitmqctl eval_file $rotate
  ^rabbitmqctl eval "ssl:clear_pem_cache()."
}

# Drained, a member hands its queues' leadership to the others and closes its
# connections before it stops. One that has not booted has neither, and
# RabbitMQ would wait for its boot to finish. systemd terminates that one.
def "main stop" [] {
  if "IDR_RABBITMQ_PEERS" in $env and (boot-state $env.HOME rabbitmqctl) not-in ["ready" "unreachable"] { return }
  try { ^rabbitmq-upgrade drain --timeout 60 }
  ^rabbitmqctl shutdown
}

# Runs as root on the host. A member that has not booted serves no queue, and
# its restart must not depend on the quorum that it waits for.
def "main restart-check" [runtime: path, admin: path, unit: string] {
  if (boot-state $runtime $admin $unit rabbitmqctl) not-in ["ready" "unreachable"] { return }
  ^$admin $unit rabbitmq-upgrade await_online_quorum_plus_one --timeout 60
}

def main [] {}
