def versioned [file: path] {
  let saved = open $file
  if $saved.version != 1 { error make {msg: $"Unknown format of ($file)"} }
  $saved
}

def membership [file: path, cfg: record] {
  let saved = versioned $file
  if $saved.value.version != 1 or $saved.value.count != $cfg.voters or ($saved.value.members | columns | length) > $cfg.voters {
    error make {msg: "The stored Weaviate voter set does not match the cluster configuration."}
  }
  $saved
}

def identity [] {
  $env.PERSISTENCE_DATA_PATH | path join .idr-weaviate.json
}

def --env cluster [] {
  if $env.IDR_WEAVIATE_CLUSTER? == null {
    if (identity | path exists) { error make {msg: "This Weaviate data belongs to a cluster."} }
    return
  }
  let cfg = open $env.IDR_WEAVIATE_CLUSTER
  let name = (versioned /run/idr-mesh/host/instance.json).state
  let file = "/run/idr-mesh/shared" | path join $cfg.id $cfg.file
  mut voters = (membership $file $cfg).value.members | columns
  while ($voters | length) < $cfg.voters {
    sleep 1sec
    $voters = (membership $file $cfg).value.members | columns
  }
  let raft = $voters | each {|node| $"($node):($cfg.raft)" }
  # Weaviate tests membership by substring of each name:port pair.
  if $name not-in $voters and ($raft | any {|entry| $entry | str contains $name }) {
    error make {msg: $"Weaviate would mistake ($name) for a voter."}
  }
  let address = own-address $cfg.ip
  $env.CLUSTER_HOSTNAME = $name
  $env.CLUSTER_BIND_ADDR = $address
  $env.CLUSTER_ADVERTISE_ADDR = $address
  $env.RAFT_JOIN = $raft | str join ","
  $env.CLUSTER_JOIN = $voters | where {|node| $node != $name }
    | each {|node| $"($node).($cfg.id).mesh:($cfg.gossip)" }
    | str join ","
}
