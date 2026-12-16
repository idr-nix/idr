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

# The mesh can lose its copy of the founding tickets. All members, including
# later learners, keep the same first quorum beside their own Raft log.
def formation [] { $env.ETCD_DATA_DIR | path join idr-formation.json }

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
  let returning = initialized
  if $local.name != $name or ($local.joined and not $returning) {
    error make {msg: "The etcd member lost its WAL or its mesh name. Restore the original state or retire it."}
  }
  let kept = if (formation | path exists) { (roster $cfg (formation)).value }
  let founders = $kept.members? | default []
  let file = $"($cfg.enrollment).json"
  let path = $cfg.directory | path join values $cfg.id $file
  loop {
    let saved = if ($path | path exists) { roster $cfg $path } else { {revision: null, value: {members: []}} }
    let observed = $saved.value.members
    if ($founders | is-not-empty) and ($observed | length) >= $cfg.cluster.count and ($observed | first $cfg.cluster.count) != $founders {
      error make {msg: "The mesh announces a different founding quorum for this etcd cluster."}
    }
    # New applicants may already be waiting. They must join as learners.
    let members = if ($founders | is-empty) {
      $observed
    } else {
      let reserved = $founders | get name
      for m in ($observed | where {|m| $m.name in $reserved }) {
        if $m not-in $founders { error make {msg: "Conflicting etcd founding ticket."} }
      }
      $founders | append ($observed | where {|m| $m.name not-in $reserved })
    }
    let assigned = $members | where name == $name
    if ($assigned | is-not-empty) {
      if $assigned.0.ticket != $local.ticket {
        error make {msg: "This mesh name is reserved for a different etcd data directory."}
      }
      if $members == $observed { return }
    }
    let next = if ($assigned | is-empty) { $members | append {name: $name, ticket: $local.ticket} } else { $members }
    # A voter upgrading without a local founding record still has a WAL.
    # Its presence rules out first bootstrap even if the shared list is lost.
    let existing = ($saved.value.existing? | default false) or ($kept.existing? | default false) or ($returning and ($observed | length) < $cfg.cluster.count and ($founders | is-empty))
    let value = {version: 1, cluster: $cfg.cluster, members: $next, existing: $existing}
    let draft = mktemp --tmpdir-path /var/lib/idr-mesh/drafts "etcd-XXXXXX"
    try {
      {replaces: $saved.revision, value: $value}
        | to json | ^install -m 0640 -g idr-mesh /dev/stdin $draft
      mv --force $draft ($cfg.directory | path join proposals $file)
    } catch {|err|
      rm --force $draft
      error make {msg: $err.msg}
    }
    sleep 1sec
  }
}

# The unit can be active for long before its peers let etcd create a log.
def await-log [] {
  while not (initialized) { sleep 1sec }
}

def "main confirm" [parameters: path] {
  let path = (open $parameters).identity
  let local = versioned $path
  if $local.joined { return }
  await-log
  # A learner can still join again with an empty disk.
  while (pending | path exists) { sleep 1sec }
  save-state $path ($local | update joined true)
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

# Neither a failed lookup nor an empty observation establishes a wait.
def peers-unready [id: string] {
  try {
    let group = versioned $"/run/idr-mesh/peers/($id).json"
    ($group.members | is-not-empty) and ($group.instances | is-empty)
  } catch { false }
}

# Local startup is complete. Only peers hold up this member.
def report-wait [] { ^systemd-notify --ready }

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
      } else {
        # Another member is still joining.
        report-wait
      }
    } else if (peers-unready $cfg.id) {
      report-wait
    }
    sleep 2sec
  }
}

# etcd serves its metrics once it has loaded its log, before it accepts
# clients. Null means that it does not serve them.
def has-leader [url: string] {
  let metrics = try { http get --raw --max-time 1sec $"($url)/metrics" | lines } catch { return null }
  if "etcd_server_has_leader 0" in $metrics { return false }
  if "etcd_server_has_leader 1" in $metrics { return true }
}

def "main started" [url: string] {
  if (has-leader $url) == null { exit 1 }
}

def main-running [] { $"/proc/($env.MAINPID? | default none)" | path exists }

def admission-wait [] { $env.IDR_ETCD_JOIN_WAIT | path join $env.INVOCATION_ID }

# Host members have no readiness monitor to report their local startup.
def "main startup" [url: string] {
  while (main-running) {
    if $env.IDR_ETCD_JOIN_WAIT? != null and (admission-wait | path exists) { return }
    if (has-leader $url) != null { return }
    sleep 500ms
  }
  error make {msg: "etcd exited during startup."}
}

# Static controllers exit after setup. Signed controllers continue watching
# for declarations, so their process lifetime does not signal readiness.
def "main rbac-startup" [url: string] {
  let installed = $env.RUNTIME_DIRECTORY | path join reconciled
  while (main-running) {
    if ($installed | path exists) and (open --raw $installed) == $env.INVOCATION_ID { return }
    if (has-leader $url) == false { return }
    sleep 500ms
  }
}

def "main run" [parameters: path, etcd: path] {
  let cfg = open $parameters
  let name = (versioned /run/idr-mesh/host/instance.json).state
  let path = $"/run/idr-mesh/shared/($cfg.id)/($cfg.enrollment).json"
  mut group = (roster $cfg $path).value
  if ($group.members | length) < $cfg.cluster.count and not ($group.existing? | default false) { report-wait }
  while ($group.members | length) < $cfg.cluster.count and not ($group.existing? | default false) {
    sleep 1sec
    $group = (roster $cfg $path).value
  }
  let founders = if ($group.existing? | default false) { [] } else { $group.members | first $cfg.cluster.count }
  if not (formation | path exists) {
    save-state (formation) {version: 1, value: ($group | update members $founders)}
  }
  let initial = $founders | each {|m| $m.name }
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
  await-log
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

# The socket supplies the address, not the requester. WireGuard allows
# each peer to send from its own /128 only.
def "main serve" [parameters: path] {
  let cfg = open $parameters
  let remote = $"http://[($env.REMOTE_ADDR)]" | url parse | get host
  let peer = $cfg.peers | transpose name url | where {|p| ($p.url | url parse | get host) == $remote } | first
  let request = ^head --bytes=256 | from json
  $env.ETCDCTL_USER = "root"
  $env.ETCDCTL_PASSWORD = open --raw ($env.CREDENTIALS_DIRECTORY | path join root-password) | str trim --right
  let live = ^etcdctl --hex member list | from json
  if not ($live.members | any {|m| $m.name? == $cfg.name and $m.peerURLs == [$cfg.url] and not ($m.isLearner? | default false) }) {
    error make {msg: "The membership coordinator must be an existing voter in the configured cluster."}
  }
  let mine = $live.members | where {|m| $m.peerURLs == [$peer.url] }
  if ($mine | is-empty) {
    if $request.action == "join" and $request.id? == null and not ($live.members | any {|m| $m.name? == $peer.name }) {
      if (can-add $live.members $peer.url) {
        ^etcdctl --hex member add $peer.name --learner $"--peer-urls=($peer.url)" | ignore
      } else if $request.reportWait? == true {
        # The other learner may need a full snapshot before it can vote.
        print ({waiting: true} | to json --raw)
      }
    }
    # Re-read after the change, including when an add reply was lost.
    return
  }
  let member = $mine.0
  if ($member.name? | is-not-empty) and $member.name != $peer.name {
    error make {msg: "The configured peer URL belongs to another member."}
  }
  let identity = {cluster: $live.header.cluster_id, id: $member.ID}
  if $request.action == "promote" {
    if $request.cluster != $identity.cluster or $request.id != $identity.id {
      error make {msg: "The learner or its cluster changed."}
    }
    if ($member.isLearner? | default false) {
      ^etcdctl --hex member promote $member.ID | ignore
      # A promotion can be refused while the learner catches up. Only
      # acknowledge a voter observed in a subsequent membership listing.
      return
    }
    print ($identity | to json --raw)
  } else if $request.action == "join" {
    print ($identity | merge {learner: ($member.isLearner? | default false), urls: ($live.members | get peerURLs | flatten)} | to json --raw)
  }
}

def request [parameters: path, message: record] {
  loop {
    # A switch can move admission while a learner waits to join or to vote.
    let cfg = versioned $parameters
    if $cfg.coordinator == null {
      error make {msg: "The membership coordinator must already be a voter. Choose another voter to admit this member."}
    }
    let reply = $message | to json --raw | ^nc -6 -N -w 12 $cfg.coordinator $cfg.port | complete
    if $reply.exit_code == 0 and ($reply.stdout | is-not-empty) {
      let response = $reply.stdout | from json
      if $message.reportWait? != true or $response.waiting? != true { return $response }
      # Only an explicit response from the coordinator establishes a
      # wait. A timeout or an empty reply says nothing about membership.
      if not (admission-wait | path exists) { touch (admission-wait) }
    }
    sleep 2sec
  }
}

def "main join" [parameters: path, etcd: path] {
  if (initialized) {
    $env.ETCD_INITIAL_CLUSTER = (versioned $parameters).initialCluster
  } else {
    let saved = if (pending | path exists) { versioned (pending) } else { {} }
    let live = request $parameters ($saved | insert action "join" | insert reportWait ($env.IDR_ETCD_JOIN_WAIT? != null))
    if not $live.learner {
      error make {msg: "Refusing to join as an existing voter without its data."}
    }
    let initial = (versioned $parameters).initialCluster | split row "," | where {|entry| ($entry | split row "=" | last) in $live.urls }
    if ($initial | length) != ($live.urls | length) or $env.ETCD_INITIAL_ADVERTISE_PEER_URLS not-in $live.urls {
      error make {msg: "The live etcd roster contains an undeclared peer."}
    }
    let learner = {version: 1, id: $live.id, cluster: $live.cluster}
    if $saved != {} and $saved != $learner {
      error make {msg: "The learner or its cluster changed during enrollment."}
    }
    save-state (pending) $learner
    $env.ETCD_INITIAL_CLUSTER = $initial | str join ","
  }
  exec $etcd
}

def "main confirm-join" [parameters: path] {
  await-log
  if not (pending | path exists) { return }
  let learner = versioned (pending)
  let result = request $parameters ($learner | insert action "promote")
  if $result.id != $learner.id or $result.cluster != $learner.cluster {
    error make {msg: "The learner or its cluster changed during promotion."}
  }
  rm (pending)
}

def main [] {}
