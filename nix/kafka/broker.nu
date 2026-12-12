def mesh-address [ip: path] {
  let addresses = (^$ip -json -6 address show dev idr-mesh scope global | from json
    | get addr_info | flatten | where prefixlen? == 128 | get local)
  if ($addresses | length) != 1 {
    error make {msg: "Kafka needs one mesh IPv6 address on idr-mesh"}
  }
  $addresses | first
}

def render [cfg: record, template: path, config_file: path, state: path, address: string] {
  let broker = $"[($address)]:($cfg.port)"
  let controller = $"[($address)]:($cfg.controllerPort)"
  let combined = $cfg.controllers == null or $cfg.nodeId <= $cfg.controllers
  let bootstrap = if $cfg.controllers == null {
    [$cfg.controllerDns $controller] | compact | str join ","
  } else {
    $cfg.voters | get endpoint | str join ","
  }
  let advertised = if $cfg.controllerHost == null { $controller } else { $"($cfg.controllerHost):($cfg.controllerPort)" }
  let listener = $"PLAINTEXT://($broker)"
  [
    (open --raw $template)
    (if $cfg.controllers != null { $"node.id=($cfg.nodeId)" })
    (if $cfg.controllers != null and $combined { "process.roles=broker,controller" })
    (if $cfg.controllers != null and $combined { "controller.quorum.auto.join.enable=true" })
    (if not $combined { "process.roles=broker" })
    (if $combined { $"listeners=($listener),CONTROLLER://($controller)" } else { $"listeners=($listener)" })
    (if $combined { $"advertised.listeners=($listener),CONTROLLER://($advertised)" } else { $"advertised.listeners=($listener)" })
    $"controller.quorum.bootstrap.servers=($bootstrap)"
    $"log.dirs=($state)"
    ""
  ] | compact | str join "\n" | save --force $config_file
}

def format-storage [cfg: record, config_file: path, ...controllers: string] {
  ^$cfg.storage format --config $config_file --cluster-id $cfg.clusterId --feature kraft.version=1 --ignore-formatted ...$controllers
}

def formatted [cfg: record] {
  $cfg.state | path join meta.properties | path exists
}

def intent-file [cfg: record] {
  $cfg.state | path join .idr-kafka-genesis
}

def intent [cfg: record] {
  let file = intent-file $cfg
  if not ($file | path exists) {
    return null
  }
  if ($file | path type) != "file" {
    error make {msg: "Invalid Kafka bootstrap intent file"}
  }
  let saved = (open --raw $file | str trim)
  if $saved !~ '^1 [A-Za-z0-9_-]{21}[AQgw]$' {
    error make {msg: "Invalid Kafka bootstrap intent"}
  }
  $saved | split row " " | last
}

def "main reserve" [parameters: path] {
  let cfg = open $parameters
  if not (formatted $cfg) and (intent $cfg) == null {
    let file = intent-file $cfg
    let pending = $"($file).new"
    let directory_id = (^$cfg.storage random-uuid | str trim)
    $"1 ($directory_id)\n" | save --force $pending
    ^$cfg.bootstrap.sync $pending
    mv --force $pending $file
    ^$cfg.bootstrap.sync $cfg.state
  }
}

def publish [cfg: record, revision: any, value: record] {
  let draft = mktemp --tmpdir-path /var/lib/idr-mesh/drafts "kafka-XXXXXX"
  try {
    {
      replaces: $revision
      value: $value
    } | to json | ^$cfg.bootstrap.install -m 0640 -g idr-mesh /dev/stdin $draft
    mv --force $draft $cfg.bootstrap.proposal
  } catch {|err|
    rm --force $draft
    error make {msg: $err.msg}
  }
}

def identity [file: path] {
  let instance = open $file
  if $instance.version != 1 { error make {msg: "Unknown mesh instance name format"} }
  $instance.state
}

def registry [cfg: record, file: path] {
  let saved = open $file
  if $saved.version != 1 or $saved.value.version != 2 or $saved.value.clusterId != $cfg.clusterId or $saved.value.controllers != $cfg.controllers {
    error make {msg: "Kafka membership does not match the cluster ID, controller count or assignment mode"}
  }
  $saved
}

# The mesh commits only one append at each revision. A concurrent loser
# retries with the winning list. A slot stays taken while its VM is down.
def "main propose" [parameters: path] {
  let cfg = open $parameters
  if (formatted $cfg) { return }
  let directory_id = intent $cfg
  if $directory_id == null { error make {msg: "Missing Kafka bootstrap intent"} }
  if $cfg.controllers == null {
    publish $cfg null {version: 1, clusterId: $cfg.clusterId, directoryId: $directory_id}
    return
  }
  let name = identity $cfg.bootstrap.identity
  let member = {name: $name, directoryId: $directory_id}
  let file = $cfg.bootstrap.stored
  loop {
    let saved = if ($file | path exists) { registry $cfg $file } else { {revision: null, value: {members: []}} }
    let members = $saved.value.members
    if ($members | any {|m| $m.name == $name }) { return }
    let expanded = if $cfg.rebalance and ($members | length) >= $cfg.controllers {
      {rebalance: ($saved.value.rebalance? | default (($members | length) + 1))}
    } else { {} }
    publish $cfg $saved.revision ({
      version: 2
      clusterId: $cfg.clusterId
      controllers: $cfg.controllers
      members: ($members | append $member)
    } | merge $expanded)
    sleep 1sec
  }
}

# Every initial controller formats the same snapshot, including the
# original directory UUIDs. Losing the data must never recreate it.
def assign [cfg: record] {
  let name = identity /run/idr-mesh/host/instance.json
  loop {
    if ($cfg.bootstrap.claim | path exists) {
      let members = (registry $cfg $cfg.bootstrap.claim).value.members
      let index = $members | enumerate | where {|entry| $entry.item.name == $name }
      if ($index | is-empty) and (formatted $cfg) {
        error make {msg: $"No Kafka assignment for ($name). Keep the mesh name with the data."}
      }
      if ($index | is-not-empty) and ($members | length) >= $cfg.controllers {
        let voters = $members | first $cfg.controllers | enumerate | each {|entry|
          let host = $"($entry.item.name).($cfg.meshId).mesh"
          let endpoint = $"($host):($cfg.controllerPort)"
          {endpoint: $endpoint, initial: $"($entry.index + 1)@($endpoint):($entry.item.directoryId)"}
        }
        let position = $index.0.index
        return ($cfg | merge {
          nodeId: ($position + 1)
          controllerHost: $"($name).($cfg.meshId).mesh"
          voters: $voters
          initialize: ($position < $cfg.controllers and (intent $cfg) == $index.0.item.directoryId)
        })
      }
    }
    print --stderr $"Waiting for ($cfg.controllers) Kafka controllers and the assignment of ($name)"
    sleep 5sec
  }
}

def initial-voter [cfg: record] {
  if not $cfg.initialize or (formatted $cfg) {
    return null
  }
  if $cfg.bootstrap == null {
    return (^$cfg.storage random-uuid | str trim)
  }
  # A missing local directory cannot distinguish first boot from data loss.
  # The mesh grants initialization once, to the directory that proposed it.
  let claim = $cfg.bootstrap.claim
  let until = (date now) + 15sec
  while not ($claim | path exists) {
    if (date now) >= $until {
      error make {msg: "Waiting for the mesh to publish the initial Kafka voter"}
    }
    sleep 200ms
  }
  let grant = open $claim
  if $grant.version != 1 or $grant.value.version != 1 or $grant.value.clusterId != $cfg.clusterId {
    error make {msg: "The mesh already holds a bootstrap claim for a different Kafka configuration"}
  }
  let directory_id = intent $cfg
  if $directory_id == $grant.value.directoryId {
    $directory_id
  }
}

def "main prepare" [parameters: path, template: path] {
  let base = open $parameters
  let cfg = if $base.controllers == null { $base } else { assign $base }
  let address = mesh-address $cfg.ip
  render $cfg $template $cfg.configFile $cfg.state $address
  let directory_id = if $cfg.controllers == null { initial-voter $cfg }
  if $cfg.controllers != null and $cfg.initialize and not (formatted $cfg) {
    format-storage $cfg $cfg.configFile "--initial-controllers" ($cfg.voters | get initial | str join ",")
  } else if $directory_id != null {
    # The storage tool's --standalone does not bracket the IPv6 address.
    let host = $cfg.controllerHost | default $"[($address)]"
    format-storage $cfg $cfg.configFile "--initial-controllers" $"($cfg.nodeId)@($host):($cfg.controllerPort):($directory_id)"
  } else {
    format-storage $cfg $cfg.configFile "--no-initial-controllers"
  }
  let file = intent-file $cfg
  if $cfg.bootstrap != null and ($file | path exists) {
    # Consume the intent before Kafka can serve any committed metadata.
    rm $file
    ^$cfg.bootstrap.sync $cfg.state
  }
}

def "main verify" [parameters: path, template: path, scratch: path] {
  let cfg = open $parameters
  let config_file = $"($scratch)/server.properties"
  let nodes = if $cfg.controllers == null { [$cfg] } else {
    [1 ($cfg.controllers + 1)] | each {|id|
      $cfg | merge {nodeId: $id, controllerHost: "kafka.test", voters: [{endpoint: $"kafka.test:($cfg.controllerPort)"}]}
    }
  }
  for node in $nodes {
    render $node $template $config_file $"($scratch)/state-($node.nodeId)" fd00::1
    format-storage $node $config_file "--no-initial-controllers"
  }
}

def "main ready" [parameters: path, kcat: path] {
  let cfg = open $parameters
  let node_id = (open --raw ($cfg.state | path join meta.properties) | lines | parse 'node.id={id}' | first | get id | into int)
  if $cfg.controllers == null or $node_id <= $cfg.controllers {
    let metrics = (http get --raw --max-time 1sec $"http://127.0.0.1:($cfg.metricsPort)/metrics")
    if not ($metrics | lines | any {|line| $line =~ '^kafka_server_raft_state\{state="(leader|follower)"' }) {
      exit 1
    }
  }
  let address = mesh-address $cfg.ip
  let metadata = (^$kcat -b $"[($address)]:($cfg.port)" -m 2 -L -J | from json)
  if $node_id not-in ($metadata.brokers | get id) {
    exit 1
  }
  # Mesh releases the restart turn on readiness. Each replacement must
  # catch up on its own partitions before another broker can go away.
  let partitions = ($metadata.topics | get partitions | flatten)
  if ($partitions | any {|partition| $node_id in ($partition.replicas | get id) and $node_id not-in ($partition.isrs | get id) }) {
    exit 1
  }
}

def "main start" [server: path, config_file: path, log_dir: path, agent: string, logging: path] {
  $env.LOG_DIR = $log_dir
  $env.KAFKA_LOG4J_OPTS = ($env.KAFKA_LOG4J_OPTS? | default $"-Dlog4j2.configurationFile=($logging)")
  $env.KAFKA_OPTS = ([$env.KAFKA_OPTS? $"-javaagent:($agent)"] | compact | str join " ")
  exec $server $config_file
}

def main [] {}
