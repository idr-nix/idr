def versioned [file: path] {
  let data = open $file
  if $data.version != 1 { error make {msg: $"Unknown mesh file format in ($file)"} }
  $data
}

# The mesh's record lists the voters' `names`, or the `candidates` of a cluster
# that still forms. A mesh whose etcd was rebuilt has lost it.
def recorded [file: path] {
  let record = if ($file | path exists) { versioned $file } else { {revision: null, value: {version: 1}} }
  if $record.value.version != 1 { error make {msg: $"Unknown format of the Pyroscope voters in ($file)"} }
  $record
}

# Where a replica saves the voters. An earlier release refuses to start one
# that has the voters' own file and is none of them, so after a rollback the
# others must not have it.
const saved_files = {
  voter: {name: "idr-raft-members.json", version: 2}
  other: {name: "idr-raft-voters.json", version: 1}
}

# The voters that this replica last ran with, or null before its first run.
def saved-voters [state: path] {
  for kind in [voter other] {
    let format = $saved_files | get $kind
    let file = $state | path join $format.name
    if ($file | path exists) {
      let saved = open $file
      if $saved.version != $format.version { error make {msg: $"Unknown format of ($file)"} }
      return {names: $saved.names, voter: ($kind == voter)}
    }
  }
}

# Without a saved list, a replica cannot tell a new cluster from one whose
# record is lost. It offers only itself: the list is complete once it has
# `count` such replicas and every registered one, which may have saved the
# voters and then replaces it.
def nominate [offered: list<string>, members: list, local: string, count: int, adopting: bool] {
  let present = $members | where registered? != false
  let names = $present | each {|peer| $peer.name? } | append $local | uniq | sort
  if $adopting {
    return (if ($names | length) >= $count { {names: ($names | first $count)} })
  }
  # A ready replica has saved the voters and restores the record.
  if ($present | any {|peer| $peer.state == ready }) { return null }
  let candidates = $offered | append $local | uniq
  # One that has gone would keep a vote forever.
  let left = $candidates | where $it in $names
  if ($left | length) >= $count and ($names | all {|name| $name in $candidates }) { return {names: ($left | first $count)} }
  if $local not-in $offered { {candidates: $candidates} }
}

def "main propose" [state: path, raft_dir: path, directory: path, mesh_id: string, key: string, count: int, unit: string] {
  let shared = $directory | path join values $mesh_id $"($key).json"
  if (recorded $shared).value.names? != null { return }
  while not ($"/run/idr-mesh-agent/registered/($unit)" | path exists) { sleep 1sec }
  let local = (versioned ($directory | path join host instance.json)).state
  let peers = $directory | path join peers $"($mesh_id).json"
  let saved = saved-voters $state
  # A metastore from before the mesh recorded voters. Its peers are the voters.
  # The directory alone proves none: it can be a mount.
  let adopting = $state | path join $raft_dir wal wal-meta.db | path exists
  print --stderr $"Waiting for ($count) Pyroscope voters for ($mesh_id), and for every registered replica to start"
  loop {
    let record = recorded $shared
    if $record.value.names? != null { return }
    let voters = if $saved != null { {names: $saved.names} } else {
      nominate ($record.value.candidates? | default []) (versioned $peers).members $local $count $adopting
    }
    if $voters != null {
      let draft = mktemp --tmpdir-path /var/lib/idr-mesh/drafts "pyroscope-XXXXXX"
      {replaces: $record.revision, value: ({version: 1} | merge $voters)}
      | to json | ^install -g idr-mesh -m 0640 /dev/stdin $draft
      mv --force $draft ($directory | path join proposals $"($key).json")
    }
    sleep 1sec
  }
}

def raft-members [mesh_id: string, key: string, count: int, member: string] {
  let file = $"/run/idr-mesh/shared/($mesh_id)/($key).json"
  if (recorded $file).value.names? == null {
    ^systemd-notify --ready
    while (recorded $file).value.names? == null { sleep 1sec }
  }
  let names = (recorded $file).value.names
  if ($names | uniq | length) != $count or ($names | length) != $count {
    error make {msg: "Pyroscope's recorded voters do not match the configured voter count"}
  }
  # An existing metastore keeps the voter set it bootstrapped with. The other
  # replicas save it too, for the record that they may have to restore.
  let saved = saved-voters $env.PWD
  if $saved == null {
    let format = if $member in $names { $saved_files.voter } else { $saved_files.other }
    {version: $format.version, names: $names} | to json | save --force $"($format.name).tmp"
    mv --force $"($format.name).tmp" $format.name
  } else if $saved.names != $names or ($saved.voter and $member not-in $names) {
    error make {msg: "Pyroscope's local voter list disagrees with the mesh"}
  }
  $names
}

def default-flag [configured: any, name: string, value: string]: nothing -> list<string> {
  if $configured == null { [$"-($name)=($value)"] } else { [] }
}

# Pyroscope exits if its initial bucket probe races publication of
# the mesh DNS zone. Wait for the storage peer, never for the service's
# own ready-only DNS entry.
def wait-for-storage [settings: record] {
  if $settings.storage.backend? != "s3" { return }
  let endpoint = $settings.storage.s3?.endpoint? | default ""
  let host = $endpoint | parse --regex '^(?<host>[0-9a-f]{12}\.mesh)(:[0-9]+)?$'
  if ($host | is-empty) { return }
  if (^getent --no-addrconfig ahostsv6 $host.0.host | complete).exit_code == 0 { return }
  ^systemd-notify --ready
  await-peer ($host.0.host | split row "." | first)
}

# A metastore voter may already be running an election while /ready fails.
def "main started" [url: string] {
  let flags = [-q --noproxy "*" --globoff --fail --silent --max-time "2"]
  let ready = ^curl ...$flags $"($url)/ready" | complete
  if $ready.exit_code == 0 { return }
  let metrics = ^curl ...$flags $"($url)/metrics" | complete
  if $metrics.exit_code != 0 or 'pyroscope_metastore_raft_state{state="Candidate"} 1' not-in ($metrics.stdout | lines) { exit 1 }
}

def main [] {}

def "main run" [pyroscope: path, ip: path, config_file: path, mesh_id: string, grpc_port: int, raft_port: int, key?: string] {
  let settings = open $config_file
  let local = own-address $ip
  let raft = $settings.metastore.raft
  let member = (versioned /run/idr-mesh/host/instance.json).state
  let advertised = $"($member).($mesh_id).mesh:($raft_port)"
  let network_flags = [
    ...(default-flag $settings.memberlist.advertise_addr? "memberlist.advertise-addr" $local)
    ...(default-flag $settings.distributor.ring.instance_id? "distributor.ring.instance-id" $member)
    ...(default-flag $settings.overrides_exporter.ring.instance_id? "overrides-exporter.ring.instance-id" $member)
    ...(default-flag $settings.segment_writer.lifecycler.id? "segment-writer.lifecycler.ID" $member)
    ...(default-flag $raft.advertise_address? "metastore.raft.advertise-address" $advertised)
    ...(default-flag $raft.server_id? "metastore.raft.server-id" ($raft.advertise_address? | default $advertised))
  ]
  let discovery_flags = if $key != null {
    let names = raft-members $mesh_id $key $raft.bootstrap_expect_peers $member
    let members = $names | each {|name| $"($name).($mesh_id).mesh" }
    let voter = $member in $names
    # The v2 components of target=all. Explicit targets on both kinds
    # of replica give them the same object-store placement policy.
    let targets = [distributor segment-writer compaction-worker query-frontend query-backend admin tenant-settings ad-hoc-profiles]
    let targets = if $voter { $targets | append metastore } else { $targets }
    let voters = if $voter and $raft.bootstrap_peers? == null {
      $members | each {|peer| $"-metastore.raft.bootstrap-peers=($peer):($raft_port)/($peer):($raft_port)"}
    } else { [] }
    let clients = $members | each {|peer| $"($peer):($grpc_port)/($peer):($raft_port)"} | str join ","
    [
      $"-target=($targets | str join ',')"
      ...$voters
      ...(default-flag $settings.metastore.address? "metastore.address" $clients)
    ]
  } else { [] }

  wait-for-storage $settings
  exec $pyroscope $"-config.file=($config_file)" ...$network_flags ...$discovery_flags
}
