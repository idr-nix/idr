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
def assign [cfg: record, template: path] {
  let name = identity /run/idr-mesh/host/instance.json
  mut started = false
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
      # Without its own entry, this instance waits for the mesh, not for peers.
      if ($index | is-not-empty) and not $started {
        # Settings that contain secrets were not checked at build time.
        let scratch = $cfg.configFile | path dirname | path join verify
        mkdir $scratch
        verify $cfg $template $scratch
        rm --recursive $scratch
        ^$cfg.notify --ready
        $started = true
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
  while not ($claim | path exists) {
    sleep 1sec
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

def prepare [base: record, template: path] {
  let cfg = if $base.controllers == null { $base } else { assign $base $template }
  let address = if $cfg.meshId == null { "::1" } else { own-address $cfg.ip }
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

def "main prepare" [parameters: path, template: path] {
  prepare (open $parameters) $template
}

def verify [cfg: record, template: path, scratch: path] {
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

def "main verify" [parameters: path, template: path, scratch: path] {
  verify (open $parameters) $template $scratch
}

def raft-metrics [cfg: record] {
  http get --raw --max-time 1sec $"http://127.0.0.1:($cfg.metricsPort)/metrics" | lines
}

def broker-metadata [cfg: record, kcat: path] {
  let address = own-address $cfg.ip
  try { ^$kcat -b $"[($address)]:($cfg.port)" -m 2 -L -J | from json } catch { null }
}

# Kafka reports its KRaft state only after it has accepted its settings and
# the identity in its storage. With a leader, the broker must also answer.
def "main started" [parameters: path, kcat: path] {
  let cfg = open $parameters
  if not (formatted $cfg) { exit 1 }
  # A restarted node can remember a leader that is gone. Its high watermark
  # is -1 until the quorum confirms one to this process.
  let waiting = raft-metrics $cfg | any {|line|
    $line =~ '^kafka_server_raft_state\{state="(unattached|candidate|prospective|voted)' or $line =~ '^kafka_server_raft_metrics_high_watermark(\{\})? -1(\.0)?$'
  }
  if not $waiting and (broker-metadata $cfg $kcat) == null { exit 1 }
}

def "main ready" [parameters: path, kcat: path] {
  let cfg = open $parameters
  if not (formatted $cfg) { exit 1 }
  let node_id = (open --raw ($cfg.state | path join meta.properties) | lines | parse 'node.id={id}' | first | get id | into int)
  if $cfg.controllers == null or $node_id <= $cfg.controllers {
    if not (raft-metrics $cfg | any {|line| $line =~ '^kafka_server_raft_state\{state="(leader|follower)"' }) {
      exit 1
    }
  }
  let metadata = broker-metadata $cfg $kcat
  if $metadata == null or $node_id not-in ($metadata.brokers | get id) {
    exit 1
  }
  # Mesh releases the restart turn on readiness. Each replacement must
  # catch up on its own partitions before another broker can go away.
  let partitions = ($metadata.topics | get partitions | flatten)
  let behind = $partitions | where {|partition| $node_id in ($partition.replicas | get id) and $node_id not-in ($partition.isrs | get id) }
  if ($behind | is-not-empty) { exit 1 }
}

def "main start" [parameters: path, template: path, server: path, log_dir: path, agent: string, logging: path] {
  let cfg = open $parameters
  # The automatic assignment can wait for other controllers.
  if $cfg.controllers != null { prepare $cfg $template }
  $env.LOG_DIR = $log_dir
  # The script's default adds -loggc, which writes up to 1.1 GB to the log
  # directory. That is in RAM.
  $env.EXTRA_ARGS = ($env.EXTRA_ARGS? | default "-name kafkaServer")
  $env.KAFKA_LOG4J_OPTS = ($env.KAFKA_LOG4J_OPTS? | default $"-Dlog4j2.configurationFile=($logging)")
  $env.KAFKA_OPTS = ([$env.KAFKA_OPTS? $"-javaagent:($agent)"] | compact | str join " ")
  exec $server $cfg.configFile
}

def main [] {}
