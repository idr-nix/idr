# Persist the disk's claim before offering it to the mesh. Even if the
# instance name survives disk loss, a blank disk cannot reform the quorum.
def "main reserve" [parameters: path] {
  let cfg = open $parameters
  let file = identity
  let name = (versioned /run/idr-mesh/host/instance.json).state
  if ($file | path exists) {
    let disk = versioned $file
    if $disk.name != $name or $disk.id != $cfg.id {
      error make {msg: "Keep the Weaviate data with the original mesh service and instance name."}
    }
    return
  }
  if ($env.PERSISTENCE_DATA_PATH | path join raft | path exists) {
    error make {msg: "Cannot identify the Weaviate member owning this Raft state."}
  }
  let draft = $"($file).new"
  {version: 1, id: $cfg.id, name: $name, storage: (random uuid)}
    | to json | save --raw --force $draft
  ^$cfg.sync $draft
  mv --force $draft $file
  ^$cfg.sync $env.PERSISTENCE_DATA_PATH
}

def registry [cfg: record] {
  $cfg.directory | path join values $cfg.id $cfg.file
}

# Only root can propose. Concurrent contenders retry against the winning
# revision. Once our own slot is settled, the unprivileged process can wait
# for the remaining voters without holding up a deployment.
def "main propose" [parameters: path] {
  let cfg = open $parameters
  let file = registry $cfg
  let name = (versioned ($cfg.directory | path join host instance.json)).state
  let storage = (versioned (identity)).storage
  mut proposed: any = -1
  loop {
    let saved = if ($file | path exists) { membership $file $cfg } else { {revision: null, value: {members: {}}} }
    let members = $saved.value.members
    if $name in $members {
      if ($members | get $name) != $storage {
        error make {msg: $"Restore the original Weaviate storage of voter ($name)."}
      }
      return
    }
    if ($members | columns | length) == $cfg.voters { return }
    if $proposed != $saved.revision {
      let draft = mktemp --tmpdir-path /var/lib/idr-mesh/drafts "weaviate-XXXXXX"
      let value = {version: 1, count: $cfg.voters, members: ($members | insert $name $storage)}
      {replaces: $saved.revision, value: $value} | to json
        | ^$cfg.install -m 0640 -g idr-mesh /dev/stdin $draft
      mv --force $draft ($cfg.directory | path join proposals $cfg.file)
      $proposed = $saved.revision
    }
    sleep 1sec
  }
}

def "main started" [parameters: path] {
  let cfg = open $parameters
  let file = "/run/idr-mesh/shared" | path join $cfg.id $cfg.file
  if ((membership $file $cfg).value.members | columns | length) < $cfg.voters { return }
  if (^$cfg.ss -Hntl $"sport = :($cfg.gossip)" | str trim | is-empty) { exit 1 }
}

# The mesh's availability limit counts non-voters too.
def "main restart" [parameters: path] {
  let cfg = open $parameters
  let voters = (membership (registry $cfg) $cfg).value.members | columns
  let name = (versioned ($cfg.directory | path join host instance.json)).state
  if ($voters | length) < $cfg.voters or $name not-in $voters { return }
  let peers = versioned ($cfg.directory | path join peers $"($cfg.id).json")
  let ready = $peers.members
    | where {|peer| $peer.state == "ready" and $peer.registered? != false and $peer.name? in $voters and $peer.name != $name }
    | each {|peer| $peer.name } | uniq
  if 2 * ($ready | length) <= $cfg.voters {
    error make {msg: $"Restarting Weaviate voter ($name) would leave no quorum."}
  }
}

def main [] {}
