# The steps of a YugabyteDB node's units: each is a call of upstream's
# programs or HTTP endpoints, and nothing is kept between runs. The commands
# take the node's node.json, which the service module writes, first.

const catalog = "yb-data/master/consensus-meta/00000000000000000000000000000000"
# The sys catalog's other files: its tablet's metadata, log and data.
const partial = [
  "yb-data/master/tablet-meta/00000000000000000000000000000000"
  "yb-data/master/wals/table-sys.catalog.uuid"
  "yb-data/master/data/rocksdb/table-sys.catalog.uuid"
]

def program [node: record, name: string] {
  $node.bin | path join $name
}

# A flag's value as text: a secret is the content of its file, and a list one
# CSV value with each element quoted.
def flag-value [value: any] {
  if ($value | describe | str starts-with "record") {
    if "csv" in ($value | columns) {
      return ($value.csv | each {|element| $"\"(flag-value $element | str replace --all '"' '""')\"" } | str join ",")
    }
    let content = open --raw $value.file | str trim --right --char "\n"
    if ($content | str contains "\n") {
      error make {msg: $"($value.file) holds more than one line, which a flag cannot."}
    }
    $content
  } else {
    $value
  }
}

# Nushell's own client does not reach an IPv6 address.
def http-get [address: string, port: int, path: string, timeout: duration] {
  let host = if ($address | str contains ":") { $"[($address)]" } else { $address }
  let url = $"http://($host):($port)($path)"
  let result = ^curl --silent --show-error --fail --globoff --noproxy "*" --max-time $"($timeout / 1sec)" $url | complete
  if $result.exit_code != 0 {
    error make {msg: $"($url): ($result.stderr | str trim)"}
  }
  $result.stdout
}

def http-master [address: string, path: string, --timeout: duration = 2sec] {
  http-get $address 7000 $path $timeout | from json
}

# The mesh address is only known at startup. Keep server and query metrics
# bounded independently of the number of tablets. The textfile collector
# supplies timestamps and rejects samples that already have one.
def samples [node: record, component: string, port: any] {
  let values = try {
    let body = http-get $node.address ($port | into int) /prometheus-metrics 5sec
    $body | parse --regex '(?mx)
      ^(?<sample>
        (?: num_tablet_servers_(?:live|dead) | tablets_in_wrong_placement
          | generic_current_allocated_bytes | rpc_connections_alive
          | handler_latency_yb_(?: tserver_TabletServerService_(?:Read|Write)
            | (?:ysql|cql)server_SQLProcessor_[a-zA-Z]+Stmt )_(?:count|sum)
        )\{[^\n]*\}\s\S+
      )(?:\x20[0-9]+)?$' | get sample
  } catch { [] }
  let up = if ($values | is-empty) { 0 } else { 1 }
  $values | append $'idr_yugabytedb_scrape_success{component="($component)"} ($up)'
}

# Only the leader can answer both cluster-wide queries locally.
def cluster-health [node: record] {
  try {
    http-master $node.address /api/v1/is-leader | ignore
    let health = http-master $node.address /api/v1/health-check
    let replication = http-master $node.address /api/v1/tablet-replication
    [
      $"idr_yugabytedb_under_replicated_tablets ($health.under_replicated_tablets | length)"
      $"idr_yugabytedb_leaderless_tablets ($replication.leaderless_tablets | length)"
    ]
  } catch { [] }
}

def "main metrics" [node_file: path, output: path] {
  loop {
    let node = open $node_file
    let metrics = ($node.metrics | transpose component port
      | where {|item| $node.selected or $item.component != "master" }
      | each {|item| samples $node $item.component $item.port } | flatten)
    let health = if $node.selected { cluster-health $node } else { [] }
    $metrics | append $health | append "" | str join "\n" | save --force $"($output).new"
    mv --force $"($output).new" $output
    sleep 30sec
  }
}

# The masters that a master lists, from its Raft configuration, each with its
# hosts; an empty list from one that has no configuration.
def masters-of [address: string, --timeout: duration = 2sec] {
  http-master --timeout $timeout $address /api/v1/masters
  | get --optional masters
  | default []
  | each {|master|
    let registration = $master.registration? | default {}
    {
      uuid: $master.instance_id.permanent_uuid
      role: ($master.role? | default "UNKNOWN_ROLE")
      hosts: (($registration.private_rpc_addresses? | default []) ++ ($registration.broadcast_addresses? | default []) | get host | uniq)
    }
  }
}

def admin [node: record, ...arguments: string] {
  capture (program $node yb-admin) $"--master_addresses=($node.masterAddresses | str join ',')" ...$arguments
}

# A program's output; an error when it fails, which a pipeline would hide.
def capture [command: string, ...arguments: string] {
  let result = run-external $command ...$arguments | complete
  if $result.exit_code != 0 {
    error make {msg: $"($command | path basename) failed: ($result.stderr | str trim)"}
  }
  $result.stdout
}

# What libpq needs to log in as yugabyte over the tablet server's socket,
# which the tablet server creates in its tmp_dir.
def ysql-environment [node: record] {
  let sockets = ls --all $node.runtime | get name | where {|name| ($name | path basename | str starts-with ".yb.") and ($name | str ends-with ":5433") }
  if ($sockets | is-empty) {
    error make {msg: "The tablet server has no YSQL socket yet."}
  }
  {PGHOST: ($sockets | first), PGPORT: "5433", PGUSER: "yugabyte", PGDATABASE: "yugabyte"}
}

# Statements of several nodes at once can conflict in the catalog: each is
# tried again after a pause.
def retry [attempts: int, action: closure] {
  for attempt in 1..$attempts {
    let failure = try { do $action; null } catch {|error| $error }
    if $failure == null {
      return
    }
    if $attempt == $attempts {
      error make {msg: $"Failed ($attempts) times, last: ($failure.msg)"}
    }
    print --stderr $"Attempt ($attempt) failed: ($failure.msg)"
    sleep ((random int 1..10) * 1sec)
  }
}

def main [] {}

def versioned [file: path] {
  let data = open --raw $file | from json
  if $data.version != 1 { error make {msg: $"Unknown format of ($file)"} }
  $data
}

# The proposal is create-only. Concurrent starts may see different peers,
# but no daemon uses a proposal until the mesh publishes the winning list.
def "main discover" [node_file: path, output: path] {
  let node = open $node_file
  let registered = $"/run/idr-mesh-agent/registered/($node.unit)"
  while not ($registered | path exists) { sleep 1sec }
  let id = (versioned $registered).state
  let address = $"($node.prefix):($id | str substring 0..<4):($id | str substring 4..)"
  let name = (versioned ($node.directory | path join host instance.json)).state
  let shared = $node.directory | path join values $node.meshId yb-masters.json
  let peers = $node.directory | path join peers $"($node.meshId).json"
  while not ($shared | path exists) {
    let others = (versioned $peers).members | each {|peer| $peer.name? }
    let candidates = $others | append $name | uniq | sort
    if ($candidates | length) >= $node.count {
      let draft = $"/var/lib/idr-mesh/drafts/($node.unit)-yb-masters.json"
      {replaces: null, value: {version: 2, masters: ($candidates | first $node.count)}}
      | to json | ^install -g idr-mesh -m 0640 /dev/stdin $draft
      mv --force $draft ($node.directory | path join proposals yb-masters.json)
      break
    }
    sleep 1sec
  }
  while not ($shared | path exists) { sleep 1sec }
  let group = (versioned $shared).value
  if $group.version != 2 {
    error make {msg: "Unsupported yb-masters membership format. Expected version 2 with instance names."}
  }
  if ($group.masters | length) != $node.count {
    error make {msg: "The stored yb-masters membership does not match the configured master count."}
  }
  let hostname = {|member| $"($member).($node.meshId).mesh" }
  let resolved = $node | merge {
    name: $name
    host: (do $hostname $name)
    address: $address
    selected: ($name in $group.masters)
    others: ($group.masters | where {|member| $member != $name })
    masterAddresses: ($group.masters | each {|member| $"(do $hostname $member):7100" })
  }
  $resolved | to json | ^install -m 0644 /dev/stdin $"($output).new"
  mv --force $"($output).new" $output
}

def "main selected" [node_file: path] {
  # The first start of the tablet server selects and starts its master.
  if not ($node_file | path exists) or not (open $node_file).selected { exit 1 }
}

def "main tserver-ready" [node_file: path] {
  let node = open $node_file
  exec (program $node yb-ts-cli) $"--server_address=[($node.address)]:9100" "--timeout_ms=4000" is_server_ready
}

# The lines of a daemon's flagfile: a comment with the digest of its unit,
# when given, and the flags with the content of their secrets.
def flagfile [node: record, daemon: record, digest?: string] {
  let flags = $daemon.flags | transpose name value | each {|flag|
    let value = if $flag.name in [rpc_bind_addresses server_broadcast_addresses webserver_interface pgsql_proxy_bind_address cql_proxy_bind_address master_addresses tserver_master_addrs] {
      $flag.value | str replace "@address@" $node.address | str replace "@host@" $node.host | str replace "@masters@" ($node.masterAddresses | str join ",")
    } else { flag-value $flag.value }
    $"--($flag.name)=($value)"
  }
  if $digest == null { $flags } else { [$"# ($digest)"] ++ $flags }
}

# Writes the daemon's flagfile, `<kind>.flags` in its runtime directory; the
# unit then starts the daemon with it.
def "main prepare" [node_file: path, kind: string, daemon_file: path, runtime: path, --digest: string] {
  let node = open $node_file
  # A restarted node can still resolve its name to the previous address
  # until the mesh DNS view reloads.
  loop {
    let lookup = ^getent ahostsv6 $node.host | complete
    let local = sys net | where name == "idr-mesh" | get ip | flatten | get address
    if $lookup.exit_code == 0 and ($lookup.stdout | split row " " | first) in $local { break }
    sleep 1sec
  }
  let daemon = open $daemon_file
  for directory in ($daemon.flags.fs_data_dirs | split row ",") {
    mkdir $directory
  }
  let decision = if $kind == "master" { join-decision $node $daemon $runtime } else { [] }
  flagfile $node $daemon $digest
  | append $decision
  | str join "\n"
  | save --force ($runtime | path join $"($kind).flags")
}

# Restarts the master when it runs with another unit or other flags than the
# node now has. The tablet server's start, in the node's rolling turn, runs
# this as root.
def "main restart-master" [node_file: path, daemon_file: path, runtime: path, digest: string, unit: string] {
  let node = open $node_file
  if not $node.selected { return }
  let running = try {
    open --raw ($runtime | path join master.flags) | lines | where {|line| not ($line | str starts-with "--master_join_existing_universe=") }
  } catch { [] }
  if $running != (flagfile $node (open $daemon_file) $digest) {
    print $"Restarting ($unit) for its changed unit or flags"
    ^systemctl restart $unit
  }
}

# `--master_join_existing_universe` only matters to a master without its sys
# catalog. A master that has one starts as upstream decides: `true` would make
# it refuse to finish an initial sys catalog restore that a restart
# interrupted. An empty master joins a cluster whose leader it finds and
# otherwise forms one with the other masters, which upstream does once every
# master in master_addresses answers.
#
# A leader that it does not find, as when the masters that have data have
# lost their quorum, makes it create a sys catalog of its own, which the
# leader's configuration does not list and which cannot win an election
# against members with longer logs. Its node can still look ready, as the
# stray master reports the others' roles; `yb-admin list_all_masters` on
# another node shows the master group without it. To recover, stop it,
# remove the master directory of its state directory, and start it once the
# cluster has a leader.
def join-decision [node: record, daemon: record, runtime: path] {
  let data = $daemon.flags.fs_data_dirs | split row "," | first
  rm --force ($runtime | path join joining.json)
  if ($data | path join $catalog | path exists) {
    return []
  }
  # A first start writes the tablet's metadata, waits for the other initial
  # masters, and only then writes the consensus metadata. One that stopped
  # in between left a sys catalog that upstream neither loads nor creates
  # again. The instance file, whose UUID the other masters may have
  # recorded, stays.
  for path in $partial {
    rm --recursive --force ($data | path join $path)
  }
  if ($node.others | is-empty) {
    return []
  }
  # Until the mesh lists another member of the service, none is reachable.
  let peers = $"/run/idr-mesh/peers/($node.meshId).json"
  let deadline = (date now) + 2min
  loop {
    let members = try { open $peers | get members.name } catch { [] }
    if ($node.others | any {|name| $name in $members }) or ((date now) > $deadline) {
      break
    }
    sleep 2sec
  }
  # A running cluster's leader may be in an election: ask a few times.
  for round in 1..3 {
    for name in $node.others {
      let host = $"($name).($node.meshId).mesh"
      if (try { http-master $host /api/v1/is-leader; true } catch { false }) {
        # The leader's configuration may list the master that this node had
        # before it lost its data. Nothing answers at the node's name
        # before its master starts, so the leader shows that master's UUID
        # rather than the new one's. `join` replaces it.
        let stale = try { masters-of $host | where {|master| $node.host in $master.hosts } | get uuid } catch { [] }
        {stale: $stale} | to json | save --force ($runtime | path join joining.json)
        return ["--master_join_existing_universe=true"]
      }
    }
    sleep 3sec
  }
  ["--master_join_existing_universe=false"]
}

# For a master that started in shell mode: once it runs, it removes the
# masters that had its name from the masters' Raft configuration and adds
# itself; the leader then copies the sys catalog to it. The mesh gives an
# instance name to one member at a time, so a master that had it does not run.
def "main join" [node_file: path, runtime: path] {
  let node = open $node_file
  let file = $runtime | path join joining.json
  if not ($file | path exists) {
    return
  }
  mut stale = open $file | get stale
  mut added = false
  loop {
    let own = try { masters-of $node.address | where {|master| $node.host in $master.hosts } } catch { [] }
    if ($own | any {|master| $master.role in ["LEADER" "FOLLOWER"] }) {
      rm --force $file
      return
    }
    if (not $added) and ($own | any {|master| $master.role == "NON_PARTICIPANT" }) {
      let uuid = $own | first | get uuid
      for old in ($stale | where {|old| $old != $uuid }) {
        print $"Removing the master ($old), which had this node's name"
        let removed = try {
          admin $node change_master_config REMOVE_SERVER $node.host "7100" $old
          true
        } catch {|error|
          print --stderr $error.msg
          $error.msg | str contains "not a member"
        }
        if $removed {
          $stale = $stale | where {|other| $other != $old }
        }
      }
      if ($stale | all {|old| $old == $uuid }) {
        print $"Adding this master, ($uuid)"
        $added = try {
          admin $node change_master_config ADD_SERVER $node.host "7100" $uuid
          true
        } catch {|error|
          print --stderr $error.msg
          # As when an earlier start of the master added it.
          $error.msg | str contains "already"
        }
      }
    }
    sleep 5sec
  }
}

# Health check of a master: the masters have a leader, and this one follows
# it or is it.
def "main master-ready" [node_file: path] {
  let node = open $node_file
  if not $node.selected { return }
  let masters = try { masters-of --timeout 4sec $node.address } catch {|error|
    print --stderr $error.msg
    exit 1
  }
  let own = $masters | where {|master| $node.host in $master.hosts }
  if not (($masters | any {|master| $master.role == "LEADER" }) and ($own | any {|master| $master.role in ["LEADER" "FOLLOWER"] })) {
    exit 1
  }
}

# Applies the flags that upstream rereads at runtime, as the tablet server's
# flags now give them.
def "main reload" [node_file: path, daemon_file: path] {
  let node = open $node_file
  let daemon = open $daemon_file
  for flag in [ysql_hba_conf_csv ysql_ident_conf_csv] {
    let value = flag-value ($daemon.flags | get --optional $flag | default "")
    run-external (program $node yb-ts-cli) $"--server_address=[($node.address)]:9100" set_flag $flag $value
  }
}

# Creates the declared roles and databases and applies the cluster's
# placement, once YSQL answers.
def "main reconcile" [node_file: path, plan_file: path] {
  let node = open $node_file
  let plan = open $plan_file
  if $plan.script != null {
    loop {
      let answered = try {
        with-env (ysql-environment $node) { capture (program $node ysqlsh) "-X" "-c" "SELECT 1" }
        true
      } catch { false }
      if $answered {
        break
      }
      sleep 3sec
    }
    let passwords = $plan.passwords
    | transpose variable file
    | reduce --fold {} {|password, all| $all | insert $password.variable (flag-value {file: $password.file}) }
    retry 10 {
      with-env ((ysql-environment $node) | merge $passwords) {
        run-external (program $node ysqlsh) "-X" "-q" "-v" "ON_ERROR_STOP=1" "-f" $plan.script
      }
    }
  }
  if $plan.placement != null {
    retry 10 { admin $node modify_placement_info $plan.placement $"($plan.replicationFactor)" }
  }
}

# ExecCondition of the backup: its timer started it, and this instance
# holds the backup lease. The main unit's start, which wants the backup unit,
# takes none.
def "main backup-due" [] {
  if ($env.TRIGGER_UNIT? | is-empty) {
    exit 1
  }
  let lease = try { open /run/idr-mesh/leases/backup.json } catch { exit 1 }
  if not ($lease.held and ($lease.until * 1_000_000_000 > (date now | into int))) {
    exit 1
  }
}

# Dumps the roles and every database that takes connections into a new set
# in backups/ of the state directory, and keeps the newest `keep` sets.
def "main backup" [node_file: path, keep: int] {
  let node = open $node_file
  let backups = $env.STATE_DIRECTORY | path join backups
  let name = date now | date to-timezone UTC | format date "%Y-%m-%dT%H:%M:%SZ"
  let partial = $backups | path join $"($name).partial"
  mkdir $partial
  with-env (ysql-environment $node) {
    run-external (program $node ysql_dumpall) "--globals-only" $"--file=($partial | path join globals.sql)"
    let databases = capture (program $node ysqlsh) "-X" "-A" "-t" "-c" "SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate AND datname <> 'system_platform' ORDER BY datname" | lines
    for database in $databases {
      run-external (program $node ysql_dump) "--create" "--include-yb-metadata" $"--file=($partial | path join $'($database).sql')" $database
    }
  }
  mv $partial ($backups | path join $name)
  let sets = ls $backups | where type == dir | get name | sort
  let complete = $sets | where {|set| not ($set | str ends-with ".partial") }
  let stale = ($sets | where {|set| $set | str ends-with ".partial" }) ++ ($complete | drop $keep)
  for set in $stale {
    rm --recursive --force $set
  }
}
