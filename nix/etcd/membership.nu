def versioned [path: path] {
  let record = open --raw $path | from json
  if $record.version != 1 { error make {msg: $"Unknown state format in ($path)"} }
  $record
}

def save-state [path: path, record: record] {
  let pending = $"($path).new"
  $record | to json | save --force $pending
  ^sync $pending
  mv --force $pending $path
  ^sync ($path | path dirname)
}

def initialized [] {
  let wal = $env.ETCD_WAL_DIR? | default ($env.ETCD_DATA_DIR | path join member wal)
  ($wal | path exists) and (ls -s $wal | any {|entry| $entry.name | str ends-with ".wal" })
}

def roster [cfg: record, path: path] {
  let saved = versioned $path
  let group = $saved.value
  if $group.version != 1 or $group.cluster != $cfg.cluster {
    error make {msg: "The etcd cluster token, initial member count or peer URL differs from the original cluster."}
  }
  $saved
}

# Only root writes proposals. Keep a ticket outside etcd's own data, so
# even the original name on a new disk cannot start another cluster.
def "main enroll" [parameters: path] {
  let cfg = open $parameters
  let registered = $"/run/idr-mesh-agent/registered/($cfg.unit)"
  while not ($registered | path exists) { sleep 1sec }
  let name = (versioned ($cfg.directory | path join host instance.json)).state
  if not ($cfg.identity | path exists) {
    if (initialized) or ($env.ETCD_DATA_DIR | path join member | path exists) {
      error make {msg: "Existing etcd data without its enrollment. Restore the identity with the member's data."}
    }
    save-state $cfg.identity {version: 1, name: $name, ticket: (random uuid), joined: false}
  }
  let local = versioned $cfg.identity
  if $local.name != $name or ($local.joined and not (initialized)) {
    error make {msg: "The etcd member lost its WAL or its mesh name. Restore the original state or retire it."}
  }
  let file = $"($cfg.enrollment).json"
  let path = $cfg.directory | path join values $cfg.id $file
  loop {
    let saved = if ($path | path exists) { roster $cfg $path } else { {revision: null, value: {members: []}} }
    let members = $saved.value.members
    let assigned = $members | where name == $name
    if ($assigned | is-not-empty) {
      if $assigned.0.ticket != $local.ticket {
        error make {msg: "This mesh name is reserved for a different etcd data directory."}
      }
      if ($members | length) >= $cfg.cluster.count { return }
    } else if not $local.joined and not (initialized) {
      let next = $members | append {name: $name, ticket: $local.ticket}
      let draft = mktemp --tmpdir-path /var/lib/idr-mesh/drafts "etcd-XXXXXX"
      try {
        {replaces: $saved.revision, value: {version: 1, cluster: $cfg.cluster, members: $next}}
          | to json | ^install -m 0640 -g idr-mesh /dev/stdin $draft
        mv --force $draft ($cfg.directory | path join proposals $file)
      } catch {|err|
        rm --force $draft
        error make {msg: $err.msg}
      }
    }
    sleep 1sec
  }
}

def "main confirm" [parameters: path] {
  let path = (open $parameters).identity
  let local = versioned $path
  if not $local.joined { save-state $path ($local | update joined true) }
}

def peer [cfg: record, name: string] {
  $"($cfg.cluster.scheme)://($name).($cfg.id).mesh:($cfg.cluster.peerPort)"
}

# Use voting peers, never the learner's local client endpoint. Keep IDs
# hexadecimal throughout: etcd's unsigned 64-bit IDs need not fit in an int.
def ctl [cfg: record, args: list<string>] {
  let peers = (versioned $"/run/idr-mesh/peers/($cfg.id).json").instances
  let endpoints = $peers | each {|p| $"($cfg.clientScheme)://($p.name).($cfg.id).mesh:($cfg.clientPort)" } | str join ","
  if $endpoints == "" { return null }
  let auth = if $cfg.password != null {
    {ETCDCTL_USER: $cfg.user, ETCDCTL_PASSWORD: (open --raw $cfg.password | str trim --right)}
  } else { {} }
  let reply = with-env ($cfg.tls | merge $auth) {
    # The lock command waits independently of etcdctl's command timeout.
    ^timeout -k 5s 30s etcdctl $"--endpoints=($endpoints)" --dial-timeout=3s --command-timeout=5s --hex --write-out=json ...$args | complete
  }
  if $reply.exit_code != 0 {
    print --stderr $reply.stderr
    return null
  }
  if $reply.stdout != "" { $reply.stdout | from json }
}

def pending [] { $env.ETCD_DATA_DIR | path join idr-learner.json }

def can-add [members: list, url: string] {
  not ($members | any {|m| $url in $m.peerURLs or ($m.isLearner? | default false) or ($m.name? | is-empty) })
}

# Recheck under the cluster's lock. Two concurrent adds can both enter
# the Raft log, and replay can attach a transport to the rejected ID.
def "main add" [parameters: path, name: string] {
  let cfg = open $parameters
  let url = peer $cfg $name
  let live = ctl $cfg [member list]
  if $live != null and (can-add $live.members $url) {
    ctl $cfg [member add $name --learner $"--peer-urls=($url)"] | ignore
  }
}

# A retry after a lost add response finds the learner by its peer URL.
def admit [cfg: record, parameters: path, name: string] {
  let url = peer $cfg $name
  loop {
    let live = ctl $cfg [member list]
    if $live != null {
      let mine = $live.members | where {|m| $url in $m.peerURLs }
      if ($mine | is-not-empty) {
        if not ($mine.0.isLearner? | default false) {
          error make {msg: "Refusing to start an existing voting member with an empty data directory."}
        }
        save-state (pending) {version: 1, id: $mine.0.ID, cluster: $live.header.cluster_id}
        return ($live.members | each {|m|
          # A concurrent learner may have a peer URL but no published name yet.
          let label = if ($m.name? | is-empty) {
            $m.peerURLs.0 | url parse | get host | split row "." | first
          } else { $m.name }
          $"($label)=($m.peerURLs.0)"
        } | str join ",")
      }
      if (can-add $live.members $url) {
        ctl $cfg [lock --ttl=20 /idr/etcd/membership $cfg.node add $parameters $name] | ignore
      }
    }
    sleep 2sec
  }
}

def "main run" [parameters: path, etcd: path] {
  let cfg = open $parameters
  let name = (versioned /run/idr-mesh/host/instance.json).state
  let group = (roster $cfg $"/run/idr-mesh/shared/($cfg.id)/($cfg.enrollment).json").value
  let initial = $group.members | first $cfg.cluster.count | get name
  $env.ETCD_NAME = $name
  $env.ETCD_INITIAL_ADVERTISE_PEER_URLS = peer $cfg $name
  $env.ETCD_ADVERTISE_CLIENT_URLS = $"($cfg.clientScheme)://($name).($cfg.id).mesh:($cfg.clientPort)"
  $env.ETCD_INITIAL_CLUSTER_STATE = "existing"
  $env.ETCD_INITIAL_CLUSTER = if (initialized) {
    $"($name)=($env.ETCD_INITIAL_ADVERTISE_PEER_URLS)"
  } else if $name in $initial {
    $env.ETCD_INITIAL_CLUSTER_STATE = "new"
    $initial | each {|n| $"($n)=(peer $cfg $n)" } | str join ","
  } else {
    admit $cfg $parameters $name
  }
  exec $etcd
}

def "main promote" [parameters: path] {
  let cfg = open $parameters
  if not (pending | path exists) { return }
  let learner = versioned (pending)
  loop {
    let live = ctl $cfg [member list]
    if $live != null {
      let mine = $live.members | where ID == $learner.id
      if $live.header.cluster_id != $learner.cluster or ($mine | is-empty) {
        error make {msg: "The etcd learner is no longer a member of this cluster."}
      }
      if not ($mine.0.isLearner? | default false) {
        rm (pending)
        return
      }
      ctl $cfg [member promote $learner.id] | ignore
    }
    sleep 2sec
  }
}

def main [] {}
