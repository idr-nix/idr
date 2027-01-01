# The steps of a YugabyteDB node's units: each is a call of upstream's
# programs or HTTP endpoints. The commands take the node's node.json, which
# the service module writes, first.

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

# What discovery resolved for the running node. It is absent while the node
# waits for the members that form the cluster.
def await-node [node_file: path] {
  while not ($node_file | path exists) { sleep 1sec }
  open $node_file
}

def "main metrics" [node_file: path, output: path] {
  loop {
    let node = await-node $node_file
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

# Whether this node's master leads.
def leads [node: record] {
  try { masters-of $node.address | any {|master| $master.role == "LEADER" and $node.host in $master.hosts } } catch { false }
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

# YSQL's socket directory, which the tablet server creates in its tmp_dir when
# it starts YSQL.
def ysql-sockets [node: record] {
  ls --all $node.runtime | get name | where {|name| ($name | path basename | str starts-with ".yb.") and ($name | str ends-with ":5433") }
}

# What libpq needs to log in as yugabyte over the tablet server's socket.
def ysql-environment [node: record] {
  let sockets = ysql-sockets $node
  if ($sockets | is-empty) {
    error make {msg: "The tablet server has no YSQL socket yet."}
  }
  {PGHOST: ($sockets | first), PGPORT: "5433", PGUSER: "yugabyte", PGDATABASE: "yugabyte"}
}

# A node runs before its cluster serves.
def await-answer [probe: closure] {
  while not (try { do $probe | ignore; true } catch { false }) { sleep 3sec }
}

def await-ysql [node: record] {
  await-answer {
    with-env (ysql-environment $node) { capture (program $node ysqlsh) "-X" "-c" "SELECT 1" }
  }
}

# Allow for a leader election or concurrent catalog changes.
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

def peers [node: record] {
  (versioned ($node.directory | path join peers $"($node.meshId).json")).members
}

# The mesh's record lists the `masters`, or the `candidates` of a cluster that
# still forms. A mesh whose etcd was rebuilt has lost it.
def recorded [directory: path, id: string] {
  let file = $directory | path join $id yb-masters.json
  let record = if ($file | path exists) { versioned $file } else { {revision: null, value: {version: 2}} }
  if $record.value.version != 2 {
    error make {msg: "Unsupported yb-masters membership format. Expected version 2 with instance names."}
  }
  $record
}

# The masters that this node last started with, or null before its first
# start. An earlier release saved none.
def saved-masters [node: record] {
  let file = $node.state | path join masters.json
  if ($file | path exists) { (versioned $file).masters }
}

def check-masters [node: record, masters: list<string>] {
  let saved = saved-masters $node
  if $saved != null and ($saved | sort) != ($masters | sort) {
    error make {msg: $"The mesh's yb-masters, ($masters | str join ', '), are not those of this node's data, ($saved | str join ', ')."}
  }
}

# A proposal whose revision another node's has replaced is dropped.
def propose [node: record, revision: any, value: record] {
  let draft = mktemp --tmpdir-path /var/lib/idr-mesh/drafts "yugabytedb-XXXXXX"
  {replaces: $revision, value: ({version: 2} | merge $value)} | to json | ^install -g idr-mesh -m 0640 /dev/stdin $draft
  mv --force $draft ($node.directory | path join proposals yb-masters.json)
}

# The other registered members, as the mesh's agent read them from etcd, or
# null until it read this node's registration with them. The workload's own
# list is empty until the mesh first applies it, and then shows every member as
# not registered until this node is.
def registered-members [node: record] {
  if not ($node.directory | path join values .fresh.json | path exists) { return null }
  let view = (versioned $"/run/idr-mesh-agent/peers/($node.unit).json").state
  if $view.self?.registrationPresent? == true {
    $view.peers | where serviceId == $node.meshId and registrationPresent == true
  }
}

# An empty node cannot tell a new cluster from one whose record is lost. It
# offers only itself: the list is complete once enough empty nodes are on it,
# and until then a node that saved the masters replaces it.
def nominate [node: record, offered: list<string>, name: string] {
  let present = registered-members $node
  if $present == null or $name in $offered { return null }
  # A node that serves has saved the masters and restores the record.
  if ($present | any {|peer| $peer.readiness.state in [ready draining] }) { return null }
  # One that has gone would never start its master, nor would one whose
  # database is stopped, which reports no checks.
  let running = $present | where {|peer| $peer.readiness.state != unready or ($peer.readiness.checks | is-not-empty) }
  let candidates = $offered | where $it in ($running | each {|peer| $peer.instanceName? }) | append $name
  if ($candidates | length) < $node.count { {candidates: $candidates} } else { {masters: ($candidates | first $node.count | sort)} }
}

# The tablet server's unit runs it when the mesh's record changes: a running
# cluster restores a lost record before empty nodes could form another.
def "main restore" [node_file: path] {
  let node = open $node_file
  let record = recorded ($node.directory | path join values) $node.meshId
  let masters = $record.value.masters? | default (saved-masters $node)
  if $masters == null { return }
  check-masters $node $masters
  if $record.value.masters? == null { propose $node $record.revision {masters: $masters} }
}

def has-data [daemon: record, kind: string] {
  data-directory $daemon | path join yb-data $kind instance | path exists
}

# No daemon uses a proposal until the mesh publishes the winning list.
def resolve-node [node: record, master: record, tserver: record] {
  if $node.meshId? == null {
    return ($node | merge {
      host: "[::1]", address: "::1", selected: true, others: [], masterAddresses: ["[::1]:7100"]
    })
  }
  let registered = $"/run/idr-mesh-agent/registered/($node.unit)"
  while not ($registered | path exists) { sleep 1sec }
  let id = (versioned $registered).state
  let address = $"($node.prefix):($id | str substring 0..<4):($id | str substring 4..)"
  let name = (versioned ($node.directory | path join host instance.json)).state
  let values = $node.directory | path join values
  let saved = saved-masters $node
  let has_data = (has-data $master master) or (has-data $tserver tserver)
  mut record = recorded $values $node.meshId
  if $saved == null and $has_data and $record.value.masters? == null {
    print --stderr "Waiting for the mesh's yb-masters: this node has data, but no saved masters of its cluster."
  }
  while $record.value.masters? == null {
    let value = if $saved != null { {masters: $saved} } else if not $has_data { nominate $node ($record.value.candidates? | default []) $name }
    if $value != null { propose $node $record.revision $value }
    sleep 1sec
    $record = recorded $values $node.meshId
  }
  let masters = $record.value.masters
  check-masters $node $masters
  if ($masters | length) != $node.count {
    error make {msg: "The stored yb-masters membership does not match the configured master count."}
  }
  let hostname = {|member| $"($member).($node.meshId).mesh" }
  $node | merge {
    name: $name
    host: (do $hostname $name)
    address: $address
    masters: $masters
    selected: ($name in $masters)
    others: ($masters | where {|member| $member != $name })
    masterAddresses: ($masters | each {|member| $"(do $hostname $member):7100" })
  }
}

# Runs as root beside the tablet server's unit, which starts it.
def "main discover" [node_file: path, output: path, master_file: path, tserver_file: path, runtime: path, digest: string, unit: string] {
  let master = open $master_file
  let resolved = resolve-node (open $node_file) $master (open $tserver_file)
  let restart = master-changed $resolved $master $runtime $digest
  # The tablet server starts once the output exists. The previous master
  # must not make the node look ready by then.
  if $restart {
    print $"Restarting ($unit) for its changed unit or flags"
    ^systemctl stop $unit
  }
  $resolved | to json | ^install -m 0644 /dev/stdin $"($output).new"
  mv --force $"($output).new" $output
  if $restart {
    if not (data-directory $master | path join $catalog | path exists) { await-member $resolved }
    # The tablet server runs without its master, whose failure the node's
    # readiness shows.
    ^systemctl start --no-block $unit
  }
}

def "main selected" [node_file: path] {
  # The first start of the tablet server selects and starts its master.
  if not ($node_file | path exists) or not (open $node_file).selected { exit 1 }
}

def data-directory [daemon: record] {
  $daemon.flags.fs_data_dirs | split row "," | first
}

# Until the mesh lists another selected member, no leader is reachable.
def await-member [node: record] {
  if ($node.others | is-empty) { return }
  let deadline = (date now) + 2min
  loop {
    let names = try { peers $node | each {|peer| $peer.name? } } catch { [] }
    if ($node.others | any {|name| $name in $names }) or ((date now) > $deadline) { return }
    sleep 2sec
  }
}

def mesh-addresses [] {
  sys net | where name == "idr-mesh" | get ip | flatten | get address
}

# Startup check of the tablet server's unit. The tablet server binds its RPC
# socket before it needs a leader. Before that, a registered node may only
# wait for the mesh's record of the masters.
def "main started" [node_file: path] {
  if (^ss -Hntl "sport = :9100" | str trim | is-not-empty) { return }
  let node = open $node_file
  let registered = mesh-addresses | any {|address| $address | str starts-with "fd" }
  if $registered and (recorded /run/idr-mesh/shared $node.meshId).value.masters? == null { return }
  exit 1
}

# Present from a tablet server's first start until the cluster has its
# declared roles and databases. It is beside the data directories, as an
# interrupted first start leaves data in them.
def first-start [] {
  $env.STATE_DIRECTORY | path join first-start
}

def peers-serve [node: record] {
  try { (versioned $"/run/idr-mesh/peers/($node.meshId).json").instances | is-not-empty } catch { false }
}

def "main tserver-ready" [node_file: path] {
  let node = open $node_file
  if (first-start | path exists) {
    if not (peers-serve $node) { exit 1 }
    rm --force (first-start)
  }
  let command = program $node yb-ts-cli
  exec $command $"--server_address=[($node.address)]:9100" "--timeout_ms=4000" is_server_ready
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

def make-data-directories [daemon: record] {
  for directory in ($daemon.flags.fs_data_dirs | split row ",") {
    mkdir $directory
  }
}

# What a start needs of this machine alone, checked before any wait for
# peers.
def "main validate" [daemon_file: path] {
  let daemon = open $daemon_file
  if not (has-data $daemon tserver) { touch (first-start) }
  $daemon.flags | values | each {|value| flag-value $value } | ignore
  make-data-directories $daemon
}

# Writes the daemon's flagfile, `<kind>.flags` in its runtime directory, with
# which the daemon starts.
def prepare [node_file: path, kind: string, daemon_file: path, runtime: path, digest?: string] {
  let node = open $node_file
  # A restarted node can still resolve its name to the previous address
  # until the mesh DNS view reloads.
  while $node.meshId? != null {
    let lookup = ^getent ahostsv6 $node.host | complete
    if $lookup.exit_code == 0 and ($lookup.stdout | split row " " | first) in (mesh-addresses) { break }
    sleep 1sec
  }
  let daemon = open $daemon_file
  make-data-directories $daemon
  let decision = if $kind == "master" { join-decision $node $daemon $runtime } else { [] }
  flagfile $node $daemon $digest
  | append $decision
  | str join "\n"
  | save --force ($runtime | path join $"($kind).flags")
}

def "main prepare-master" [node_file: path, daemon_file: path, runtime: path, digest: string] {
  prepare $node_file master $daemon_file $runtime $digest
}

# The main process, which becomes the tablet server once discovery has
# resolved the node.
def "main serve" [node_file: path, daemon_file: path, runtime: path, rules: path, discovery: string] {
  while not ($node_file | path exists) {
    if (^systemctl is-failed --quiet $discovery | complete).exit_code == 0 {
      error make {msg: $"($discovery) failed."}
    }
    sleep 1sec
  }
  let node = open $node_file
  if $node.meshId? != null and (saved-masters $node) == null {
    let file = $node.state | path join masters.json
    {version: 1, masters: $node.masters} | to json | save --force $"($file).new"
    # A power failure would leave an empty file, and the node could not start.
    ^sync $"($file).new"
    mv --force $"($file).new" $file
    ^sync $node.state
  }
  prepare $node_file tserver $daemon_file $runtime
  let command = program $node yb-tserver
  # refresh_flags rereads only the last flagfile.
  exec $command $"--flagfile=($runtime)/tserver.flags" $"--flagfile=($rules)"
}

# Writes the flagfile of the YSQL authentication rules. It runs as root: with
# the groups of the rules' secrets in the unit, a rule with another secret
# would restart the node.
def "main rules" [rules_file: path, output: path, user: string] {
  # Within a pipeline to install, an unusable secret would only cut the flags
  # short.
  let flags = open $rules_file | get flags | transpose name value
    | each {|flag| $"--($flag.name)=(flag-value $flag.value)\n" } | str join
  # Upstream would end the flag there, and log all of its rules to refuse it.
  if ($flags | str contains "\r") {
    error make {msg: "A YSQL authentication rule holds a carriage return, which a flag cannot."}
  }
  $flags | ^install -m 0600 -o $user /dev/stdin $"($output).new"
  mv --force $"($output).new" $output
}

# Whether a selected node's master does not run, or runs with another unit or
# other flags than the node now has.
def master-changed [node: record, daemon: record, runtime: path, digest: string] {
  if not $node.selected { return false }
  let running = try {
    open --raw ($runtime | path join master.flags) | lines | where {|line| not ($line | str starts-with "--master_join_existing_universe=") }
  } catch { [] }
  $running != (flagfile $node $daemon $digest)
}

# Replicas that lag, as those of a new node, catch up by themselves. A server
# that does not answer may be down: its replicas are no reason to wait.
def await-quorum [node: record, tablet_server: string, ids: string, timeout: int, deadline: datetime] {
  let ask = { admin $node $"--timeout_ms=($timeout * 1000)" are_nodes_safe_to_take_down $ids | ignore }
  loop {
    let failure = try {
      # This request waits for a leader. Only an answer of one that already
      # knew this node's tablets counts.
      do $ask
      let leader = informed-leader $node $tablet_server
      do $ask
      if (leader-host $node) == $leader { return }
      "The leading master changed during the check."
    } catch {|error| $error.msg }
    let lagging = ($failure | str contains "not have enough replicas") and not ($failure | str contains "did not respond")
    let uninformed = $failure | str starts-with "The leading master"
    if not ($lagging or $uninformed) or (date now) > $deadline { error make {msg: $failure} }
    sleep ((random int 1..3) * 1sec)
  }
}

# The host of the master that says it leads. The node's own master does not
# know the leader while its flags cut it off from the others.
def leader-host [node: record] {
  for address in $node.masterAddresses {
    let host = $address | split row ":" | first
    if (try { http-master --timeout 4sec $host /api/v1/is-leader; true } catch { false }) { return $host }
  }
  error make {msg: "No master leads."}
}

# The host of the leading master, once it knows this node's tablets. A new
# leader learns them from the tablet server's next heartbeat. Before, it finds
# none that the node's stop could harm.
def informed-leader [node: record, tablet_server: string] {
  let leader = leader-host $node
  let own = run-external (program $node yb-ts-cli) $"--server_address=[($node.address)]:9100" is_server_ready | complete
    | get stdout | parse --regex '/(?<tablets>[0-9]+) tablets' | first --strict | get tablets | into int
  let known = http-master --timeout 4sec $leader /api/v1/tablet-servers | values | each { values } | flatten
    | where permanent_uuid == $tablet_server | each {|server| $server.user_tablets_total + $server.system_tablets_total }
    | append 0 | math max
  if $known < $own {
    error make {msg: $"The leading master knows ($known) of this node's ($own) tablets."}
  }
  $leader
}

# Run inside the mesh turn. A tablet server and its master can have
# different Raft peers, and a tablet-server-only change leaves the master up.
def "main restart-check" [node_file: path, master_file: path, runtime: path, digest: string, timeout: int, catch_up: int] {
  let node = open $node_file
  let deadline = (date now) + $catch_up * 1sec
  let restart_master = master-changed $node (open $master_file) $runtime $digest
  let leading = {
    # Reassigning the mesh address has already taken the node offline.
    # Only the restart can bind its replacement.
    if (capture ip "-6" "-o" address show dev idr-mesh to $"($node.address)/128" | is-empty) { return false }
    let status = capture (program $node yb-ts-cli) $"--server_address=[($node.address)]:9100" status
    let tablet = $status | parse --regex 'permanent_uuid: "(?<uuid>[0-9a-f]{32})"' | first --strict | get uuid
    let master = if $restart_master {
      masters-of --timeout 4sec $node.address | where {|m| $node.host in $m.hosts } | first --strict | get uuid
    }
    let ids = [$tablet $master] | compact | str join ","
    await-quorum $node $tablet $ids $timeout $deadline
    if $master == null { return false }
    # Stepdown acts on the current leader. Confirm its identity after the
    # safety RPC, then require a successor that can serve that same RPC.
    (leader-host $node) == $node.host
  }
  # The leader may hand over even if its response never reaches us.
  # Recheck quorum and ownership on every attempt.
  retry 3 {
    if not (do $leading) { return }
    print $"Transferring master leadership from ($node.host)"
    admin $node master_leader_stepdown | ignore
    if (do $leading) { error make {msg: "Waiting for a new master leader"} }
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
  let data = data-directory $daemon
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
  let led = $masters | any {|master| $master.role == "LEADER" }
  if $led and ($own | any {|master| $master.role in ["LEADER" "FOLLOWER"] }) { return }
  exit 1
}

# Applies the written authentication rules. A node that still waits for its
# cluster reads them when it starts the tablet server.
def "main reload" [node_file: path, rules: path] {
  if not ($node_file | path exists) { return }
  let node = open $node_file
  if not (open --raw $"/proc/($env.MAINPID)/cmdline" | str contains $"--flagfile=($rules)") {
    error make {msg: $"The tablet server started without ($rules). It applies the rules when it restarts."}
  }
  # YSQL's configuration follows only set_flag, whose arguments every process
  # can see. Setting any flag of YSQL to the value that it started with applies
  # the refreshed rules too. An explicit flag overrides ysql_pg_conf_csv, so
  # this is one that nobody sets there.
  let trigger = "ysql_yb_index_state_flags_update_delay"
  let value = open --raw ($node.runtime | path join tserver.flags) | lines | parse $"--($trigger)={value}" | get value | append "0" | first
  let before = date now | format date "%+"
  for arguments in [[refresh_flags] [set_flag $trigger $value]] {
    run-external (program $node yb-ts-cli) $"--server_address=[($node.address)]:9100" ...$arguments
  }
  # A YSQL that has not started yet reads the refreshed rules when it does.
  if (ysql-sockets $node | is-empty) { return }
  # set_flag also succeeds when YSQL's files could not be written, and YSQL
  # only logs that it keeps the old rules of a file with a line that it cannot
  # read. Its views show the line without fields, but not always with an error.
  # YSQL accepts this connection after it has handled the reload.
  let query = $"
    SELECT 'It keeps the old ysql_hba_conf_csv: pg_hba_file_rules shows the lines that it cannot read.' FROM pg_hba_file_rules WHERE type IS NULL
    UNION SELECT 'It keeps the old ysql_ident_conf_csv: pg_ident_file_mappings shows the lines that it cannot read.' FROM pg_ident_file_mappings WHERE map_name IS NULL
    UNION SELECT 'It has not reloaded its files.' WHERE pg_conf_load_time\(\) < '($before)'"
  let ask = { with-env (ysql-environment $node) { capture timeout "10" (program $node ysqlsh) "-X" "-A" "-t" "-c" $query | lines } }
  let unused = try { do $ask } catch {
    # As while a tablet elects its leader.
    sleep 5sec
    try { do $ask } catch {|error| error make {msg: $"YSQL did not answer and may still use the old authentication rules: ($error.msg)"} }
  }
  if ($unused | is-not-empty) {
    error make {msg: $"YSQL does not use all of the new authentication rules. ($unused | str join ' ')"}
  }
}

# Since when the declared configuration waits to be applied, or 0. systemd
# keeps the file while it restarts a failed unit, so that attempts which fail
# one after another count as one wait. `cluster` is the same on every member,
# whatever its machine and service name, or `standalone`.
def report-configuration [cluster: any, pending: bool] {
  if $cluster == null { return }
  try {
    let file = $env.RUNTIME_DIRECTORY | path join configuration.prom
    let since = if $pending {
      try { open --raw $file | parse --regex '\s(?<since>[1-9][0-9]*)\s*$' | get 0.since | into int } catch { date now | format date "%s" | into int }
    } else { 0 }
    let metric = "idr_yugabytedb_configuration_pending_since_timestamp_seconds"
    let labels = if $cluster == "standalone" { "" } else { $'{idr_yugabytedb_cluster="($cluster)"}' }
    $"# TYPE ($metric) gauge\n($metric)($labels) ($since)\n" | save --force $"($file).new"
    mv --force $"($file).new" $file
  } catch {|error| print --stderr $"Reporting the configuration's state failed: ($error.msg)" }
}

# Creates the declared roles and databases and applies the cluster's
# placement, once the cluster answers.
#
# Concurrent DDL conflicts, also with that of clients. While a cluster forms,
# the node of the master leader applies the script before any node serves.
def "main reconcile" [node_file: path, plan_file: path, --report: string] {
  report-configuration $report true
  let plan = open $plan_file
  let passwords = $plan.passwords
    | transpose variable file
    | reduce --fold {} {|password, all| $all | insert $password.variable (flag-value {file: $password.file}) }
  # A member can be running before discovery has assigned the masters.
  # An ordinary change of a serving cluster still waits for reconciliation.
  let serving = $plan.report == null or (try { (open $plan.report).ready } catch { false })
  if not $serving { ^systemd-notify --ready }
  let node = await-node $node_file
  let applied = if $node.meshId? != null and (first-start | path exists) and not (peers-serve $node) {
    while (first-start | path exists) and not (leads $node) { sleep 1sec }
    not (first-start | path exists)
  } else { false }
  if $plan.script != null and not $applied {
    await-ysql $node
    retry 10 {
      with-env ((ysql-environment $node) | merge $passwords) {
        run-external (program $node ysqlsh) "-X" "-q" "-v" "ON_ERROR_STOP=1" "-f" $plan.script
      }
    }
  }
  if $plan.placement != null {
    await-answer { admin $node list_all_masters }
    retry 10 { admin $node modify_placement_info $plan.placement $"($plan.replicationFactor)" }
  }
  rm --force (first-start)
  report-configuration $report false
  if $serving { ^systemd-notify --ready }
}

def report-backup [cluster: any, event: string] {
  if $cluster != null { scheduled-backup $env.STATE_DIRECTORY "yugabytedb" $cluster $event }
}

def "main backup-stopped" [--report: string] {
  report-backup $report "stop"
}

# Whether this instance holds the backup lease, or null without a current
# report. The mesh also dates a report that another instance holds it.
def holds-backup-lease [] {
  try {
    let lease = open /run/idr-mesh/leases/backup.json
    if $lease.version == 1 and $lease.until * 1_000_000_000 > (date now | into int) { $lease.held }
  }
}

# ExecCondition of the backup, as root: its timer started it. The main unit's
# start, which wants the backup unit, takes none. Ask the start's own job: a
# later start keeps the TRIGGER_UNIT of an earlier one.
def "main backup-triggered" [unit: string] {
  let job = ^systemctl show --property=Job --value $unit | str trim
  let trigger = ^busctl --json=short get-property org.freedesktop.systemd1 $"/org/freedesktop/systemd1/job/($job)" org.freedesktop.systemd1.Job ActivationDetails | from json | get data
  if ($trigger | is-empty) { exit 1 }
}

# ExecCondition of the backup: this instance holds the backup lease. A backup
# missed while the machine was off is due at the main unit's start, before
# YSQL answers. The mesh decides on the lease only after that, once the
# node's readiness checks pass.
def "main backup-due" [node_file: path, --report: string] {
  report-backup $report "due"
  let node = await-node $node_file
  await-ysql $node
  if $node.meshId? == null { return }
  mut held = holds-backup-lease
  for _ in 1..30 {
    if $held != null { break }
    sleep 1sec
    $held = holds-backup-lease
  }
  if $held == false { report-backup $report "standby" }
  if $held != true {
    exit 1
  }
}

# Dumps the roles and every database that takes connections into a new set
# in backups/ of the state directory, and keeps the newest `keep` sets.
def "main backup" [node_file: path, keep: int, --report: string] {
  report-backup $report "start"
  let node = open $node_file
  let backups = $env.STATE_DIRECTORY | path join backups
  let name = date now | date to-timezone UTC | format date "%Y-%m-%dT%H:%M:%SZ"
  # The backup's unit removes it by this name when it stops. An earlier release
  # named each by its time.
  let partial = $backups | path join current.partial
  rm --recursive --force $partial ...(glob ($backups | path join "*.partial"))
  mkdir $partial
  with-env (ysql-environment $node) {
    run-external (program $node ysql_dumpall) "--globals-only" $"--file=($partial | path join globals.sql)"
    let databases = capture (program $node ysqlsh) "-X" "-A" "-t" "-c" "SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate AND datname <> 'system_platform' ORDER BY datname" | lines
    for database in $databases {
      run-external (program $node ysql_dump) "--create" "--include-yb-metadata" $"--file=($partial | path join $'($database).sql')" $database
    }
  }
  mv $partial ($backups | path join $name)
  report-backup $report "success"
  for set in (ls $backups | where type == dir | get name | sort | drop $keep) {
    rm --recursive --force $set
  }
}
