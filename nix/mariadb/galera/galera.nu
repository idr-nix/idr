# One disk founds the cluster. The mesh stores that disk's random ID, not
# only its instance name, so a blank replacement under the same name joins.
#
# Cold bootstrap, when no member is in a primary component and Galera cannot
# recover one, as after a clean stop of every member:
#   1. Start the members. Each logs "Galera position of <name>: <uuid>:<seqno>".
#   2. Stop the service on every member. Make sure that one you cannot reach
#      is down and stays down.
#   3. Choose the highest seqno. Members with different UUIDs hold different
#      histories: decide which to keep before going on.
#   4. On that member alone, as root, write its position to
#      <data directory>/.idr-galera-bootstrap and start the service.
#   5. Once it is ready, start the others.
# The file works once, and only for the exact position it names. If the
# founder was lost before it ever became ready, no member has data: write
# "new" on one empty member instead.

def versioned [file: path] {
  let saved = open $file
  if $saved.version != 1 { error make {msg: $"Unknown format of ($file)"} }
  $saved
}

def present [cfg: record, file: string] {
  $cfg.data | path join $file | path exists
}

def identity [cfg: record] {
  $cfg.data | path join .idr-galera.json
}

def save-identity [cfg: record, disk: record] {
  let file = identity $cfg
  let draft = $"($file).new"
  $disk | to json | save --raw --force $draft
  ^$cfg.sync $draft
  mv --force $draft $file
  ^$cfg.sync $cfg.data
}

def others [snapshot: path, name: string] {
  (versioned $snapshot).members | where {|m| $m.name? != null and $m.name != $name }
}

def ready-others [snapshot: path, name: string] {
  others $snapshot $name | where {|m| $m.state == "ready" and $m.registered? != false }
}

def status [cfg: record] {
  let client = [
    $cfg.client "--no-defaults" $"--socket=($cfg.socket)" $"--user=($cfg.user)"
    "--connect-timeout=2" "--batch" "--skip-column-names"
    "--execute=SHOW GLOBAL STATUS WHERE Variable_name IN ('wsrep_ready', 'wsrep_cluster_status', 'wsrep_cluster_size', 'wsrep_local_state_comment')"
  ]
  # The socket authenticates the service's own account.
  let command = if (is-admin) {
    [$cfg.setpriv $"--reuid=($cfg.user)" $"--regid=($cfg.user)" "--clear-groups"] | append $client
  } else {
    $client
  }
  run-external ($command | first) ...($command | skip 1)
    | lines
    | split column "\t" name value
    | transpose --header-row --as-record
}

# Without this position, a member that crashed could not show how recent
# its data is.
def recover [cfg: record] {
  # The rsync SST method requires an address, though recovery never connects to it.
  let run = ^$cfg.server $"--defaults-file=($cfg.config)" "--wsrep-on=ON" "--wsrep-recover" "--wsrep-cluster-address=gcomm://[::1]" "--skip-networking" "--disable-log-error" | complete
  let found = $run.stderr | lines | parse --regex 'WSREP: Recovered position:\s*(?<position>\S+)'
  if $run.exit_code != 0 or ($found | is-empty) {
    # Other lines can quote settings.
    for line in ($run.stderr | lines | where {|line| $line =~ 'InnoDB:' }) { print --stderr $line }
    error make {msg: $"MariaDB could not recover its Galera position, exit code ($run.exit_code)."}
  }
  ($found | last).position
}

def founder [cfg: record] {
  let file = "/run/idr-mesh/shared" | path join $cfg.id $cfg.file
  while not ($file | path exists) { sleep 1sec }
  let value = (versioned $file).value
  if $value.version != 1 { error make {msg: "Unknown format of the stored Galera founder."} }
  $value
}

def "main reserve" [parameters: path] {
  let cfg = open $parameters
  let standalone = $cfg.data | path join .idr-mariadb.json
  let marked = $standalone | path exists
  if $marked {
    let user = (versioned $standalone).user
    if $user != $cfg.user {
      error make {msg: $"The administrator of this database is ($user). Set idr.mariadb.user to that name on every member."}
    }
  }
  if (identity $cfg | path exists) { return }
  if $marked and not (present $cfg mysql) {
    error make {msg: $"($cfg.data) was initialized but its system tables are missing. Restore the data."}
  }
  # Some SST methods remove this file with the rest of the old data.
  let member = present $cfg grastate.dat
  save-identity $cfg {
    version: 1
    storage: (random uuid)
    member: $member
    adopted: ((not $member) and (present $cfg mysql) and not (present $cfg .idr-ready))
  }
}

# Only root can propose. The mesh stores one of several concurrent proposals.
def "main propose" [parameters: path] {
  let cfg = open $parameters
  let stored = $cfg.directory | path join values $cfg.id $cfg.file
  if ($stored | path exists) { return }
  let disk = versioned (identity $cfg)
  let name = (versioned ($cfg.directory | path join host instance.json)).state
  let draft = mktemp --tmpdir-path /var/lib/idr-mesh/drafts "galera-XXXXXX"
  {replaces: null, value: {version: 1, name: $name, storage: $disk.storage}} | to json
    | ^$cfg.install -m 0640 -g idr-mesh /dev/stdin $draft
  mv --force $draft ($cfg.directory | path join proposals $cfg.file)
  # A member proposes only to restore a lost value, so that no newcomer
  # founds a second cluster. It starts from its own data meanwhile.
  if $disk.member { return }
  while not ($stored | path exists) { sleep 1sec }
}

def "main plan" [parameters: path] {
  let cfg = open $parameters
  let snapshot = $"/run/idr-mesh/peers/($cfg.id).json"
  let name = (versioned /run/idr-mesh/host/instance.json).state
  let address = own-address $cfg.ip
  let disk = versioned (identity $cfg)

  let founding = (not $disk.member) and ((founder $cfg).storage == $disk.storage)
  # Galera keeps gvwstate.dat while the member belongs to a primary component.
  let returning = $disk.member or (present $cfg gvwstate.dat)
  # .idr-ready marks an interrupted initialization, which has to resume.
  # A founder can also stop after it, before Galera writes grastate.dat.
  let initialized = (not (present $cfg .idr-ready)) and (
    $disk.adopted or (present $cfg grastate.dat) or ($founding and (present $cfg mysql))
  )
  let recoverable = $initialized and ($disk.adopted or $founding or $returning)
  let position = if (present $cfg sst_in_progress) {
    null
  } else if $recoverable {
    recover $cfg
  } else {
    "new"
  }
  print --stderr $"Galera position of ($name): ($position | default 'incomplete copy')"

  let permit = $cfg.data | path join .idr-galera-bootstrap
  let authorized = $permit | path exists
  if $authorized {
    if (open --raw $permit | str trim) != $position {
      error make {msg: $"($permit) does not name the position of this member. Correct or remove it."}
    }
    if (ready-others $snapshot $name | is-not-empty) {
      error make {msg: $"The cluster has a ready member. Remove ($permit) to join it."}
    }
    rm $permit
    ^$cfg.sync $cfg.data
    let state = $cfg.data | path join grastate.dat
    if ($state | path exists) {
      let text = open --raw $state | str replace "safe_to_bootstrap: 0" "safe_to_bootstrap: 1"
      $text | save --raw --force $state
    }
  }

  let bootstrap = $founding or $authorized
  if not $bootstrap {
    if $disk.adopted and not $disk.member {
      error make {msg: "Joining would replace this standalone database with the cluster's data. Move it away to join with an empty directory."}
    }
    # Newcomers join only a working cluster. Returning members must find
    # one another first to recover a primary component.
    if not $returning and (ready-others $snapshot $name | is-empty) {
      print --stderr "Waiting for a ready Galera member."
      while (ready-others $snapshot $name | is-empty) { sleep 1sec }
    }
  }

  # Addresses need no DNS answer, which the service name lacks until a
  # member is ready. Galera skips the member's own address, which keeps the
  # list from being empty: that would be a request to bootstrap. A failed
  # start reads the current members again.
  let seeds = others $snapshot $name
    | get address
    | append $address
    | each {|seed| $"[($seed)]:($cfg.ports.group)" }
    | str join ","
  # The last value in the option file replaces the others as a whole.
  # Within it, the last setting of a key wins.
  let provider = ^$cfg.defaults $"--defaults-file=($cfg.config)" "--mysqld"
    | lines
    | parse --regex '^--(?:loose[-_])?wsrep[-_]provider[-_]options=(?<value>.*)$'
    | last 1
    | each {|option| $option.value | str trim | str trim --right --char ";" }
    | compact --empty
    | append $"gmcast.listen_addr=tcp://[($address)]:($cfg.ports.group)"
    | append $"ist.recv_addr=[($address)]:($cfg.ports.ist)"
    | str join ";"
    | str replace --all '\' '\\'
    | str replace --all '"' '\"'
  # The server would parse the rest of a longer line as another option.
  if ($provider | str length --utf-8-bytes) > 4000 {
    error make {msg: "wsrep_provider_options is too long for an option file."}
  }
  # The options can hold secrets, which other users could read in arguments.
  # Each start writes the option file anew.
  "[mysqld]\nwsrep_provider_options=\"" + $provider + "\"\n" | save --raw --append $cfg.config

  let action = if $bootstrap {
    if $initialized { "start" } else { "initialize" }
  } else if $returning {
    "start"
  } else {
    "join"
  }
  let args = [
    "--wsrep-on=ON"
    $"--wsrep-node-name=($name)"
    $"--wsrep-node-address=[($address)]:($cfg.ports.group)"
    $"--wsrep-node-incoming-address=[($address)]:($cfg.port)"
    $"--wsrep-sst-receive-address=[($address)]:($cfg.ports.sst)"
    $"--wsrep-cluster-address=gcomm://($seeds)"
  ]
    | append (if $recoverable and $position != null { [$"--wsrep-start-position=($position)"] } else { [] })
    | append (if $bootstrap { ["--wsrep-new-cluster"] } else { [] })
  print ({version: 1, action: $action, args: $args} | to json --raw)
}

def "main ready" [parameters: path] {
  let cfg = open $parameters
  let state = status $cfg
  if $state.wsrep_ready != "ON" or $state.wsrep_cluster_status != "Primary" or $state.wsrep_local_state_comment != "Synced" {
    exit 1
  }
  # Newcomers join only ready members. Recording membership before the
  # first success means that a founder without the record is still alone,
  # and can safely repeat an interrupted bootstrap.
  let file = identity $cfg
  if ($file | path exists) {
    let disk = versioned $file
    if not $disk.member { save-identity $cfg ($disk | update member true) }
  }
}

# A clean stop leaves the primary component without costing it quorum, so
# another ready member is enough. The mesh limits concurrent restarts.
def "main restart" [parameters: path] {
  let cfg = open $parameters
  # A server still starting or waiting for its peers has no socket.
  if not ($cfg.socket | path exists) { return }
  let state = status $cfg
  if $state.wsrep_cluster_status != "Primary" {
    # A clean stop deletes the view from which Galera could recover.
    error make {msg: "This Galera member is cut off from the primary component. Reconnect its peers instead of restarting it."}
  }
  if $state.wsrep_local_state_comment starts-with "Donor" {
    error make {msg: "This Galera member is desynchronized, as while it copies its data to another member. Retry when it is synced."}
  }
  if $state.wsrep_cluster_size == "1" {
    error make {msg: "This is the only Galera member, and would need a cold bootstrap after a restart. Add a member first, or stop it and authorize the bootstrap."}
  }
  let name = (versioned ($cfg.directory | path join host instance.json)).state
  if (ready-others ($cfg.directory | path join peers $"($cfg.id).json") $name | is-empty) {
    error make {msg: "No other Galera member is ready to serve."}
  }
}

def main [] {}
