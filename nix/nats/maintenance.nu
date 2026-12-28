def "main ready" [parameters: path] {
  let cfg = open $parameters
  http get --raw --max-time 2sec $"($cfg.monitor)/healthz" | ignore
  # After a cold boot both the mesh view and service DNS can be empty, and
  # the original founder may have retired. Save names, never IP addresses.
  let snapshot = $"/run/idr-mesh/peers/($cfg.id).json"
  let stamp = $cfg.runtime | path join checked
  let changed = ls $snapshot | first | get modified
  if ($stamp | path exists) and (ls $stamp | first | get modified) == $changed { return }
  let name = (nats-read /run/idr-mesh/host/instance.json).state
  let registered = (nats-read $snapshot).members
    | where {|m| $m.name? != null and $m.name != $name and $m.registered? != false }
    | each {|m| $m.name }
  let file = $cfg.state | path join .idr-nats-peers.json
  let saved = if ($file | path exists) { (nats-read $file).names } else { [] }
  mut names = $registered | append $saved | uniq | sort
  # A peer disappearing from the mesh can be temporary. Forget it only
  # when JetStream reports all members by name and it has left the group.
  if ($names | length) > ($registered | length) {
    let meta = try { (http get --max-time 1sec $"($cfg.monitor)/varz").jetstream.meta } catch { null }
    if $meta != null {
      let others = $meta.replicas? | default [] | each {|p| $p.name } | where {|n| $n =~ '^[a-z0-9-]+$' }
      if ($others | length) + 1 == $meta.cluster_size {
        $names = $names | where {|n| $n in $registered or $n in $others }
      }
    }
  }
  if ($names | is-not-empty) and $names != $saved {
    let draft = $"($file).new"
    {version: 1, names: $names} | to json | save --raw --force $draft
    mv --force $draft $file
  }
  touch --timestamp $changed $stamp
}

def quorum [group: record, name: string, ready: list<string>, label: string] {
  let peers = $group.replicas? | default []
  let size = $group.cluster_size? | default (1 + ($peers | length))
  if $size == 1 and $group.desired? == null { return }
  # Followers have no replication measurements for other followers.
  # Their mesh readiness still checks every local JetStream assignment.
  let live = $peers | where {|p|
    $p.name in $ready and $p.offline? != true and $p.pending? != true and ($group.leader? != $name or $p.current == true)
  } | each {|p| $p.name } | uniq
  if $group.leader? == null or $group.desired? != null or $group.rescue? == true or 2 * ($live | length) <= $size {
    error make {msg: $"Restarting NATS member ($name) could lose quorum for ($label)."}
  }
}

def "main restart" [parameters: path] {
  let cfg = open $parameters
  let name = (nats-read ($cfg.directory | path join host instance.json)).state
  let peers = nats-read ($cfg.directory | path join peers $"($cfg.id).json")
  let ready = $peers.members
    | where {|m| $m.state == "ready" and $m.registered? != false and $m.name? != null and $m.name != $name }
    | each {|m| $m.name }
  let js = http get --max-time 10sec $"($cfg.monitor)/jsz?accounts=1&streams=1&consumers=1&limit=2147483647"
  quorum $js.meta_cluster $name $ready metadata
  let accounts = $js.account_details? | default []
  if ($accounts | length) != $js.total { error make {msg: "Incomplete JetStream account inventory."} }
  for account in $accounts {
    for stream in ($account.stream_detail? | default []) {
      let label = $"($account.id)/($stream.name)"
      quorum $stream.cluster $name $ready $label
      for consumer in ($stream.consumer_detail? | default []) {
        quorum $consumer.cluster $name $ready $"($label)/($consumer.name)"
      }
    }
  }
}

def main [] {}
