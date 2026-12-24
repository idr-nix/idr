def versioned [file: path] {
  let data = open $file
  if $data.version != 1 { error make {msg: $"Unknown mesh file format in ($file)"} }
  $data
}

# Peer views need not agree during startup. Propose once with no previous
# revision and use only the membership the mesh publishes.
def "main propose" [directory: path, mesh_id: string, key: string, count: int, unit: string] {
  let shared = $directory | path join values $mesh_id $"($key).json"
  if ($shared | path exists) { return }
  while not ($"/run/idr-mesh-agent/registered/($unit)" | path exists) { sleep 1sec }
  let local = (versioned ($directory | path join host instance.json)).state
  let peers = $directory | path join peers $"($mesh_id).json"
  print --stderr $"Waiting for ($count) Pyroscope voters for ($mesh_id)"
  while not ($shared | path exists) {
    let others = (versioned $peers).members | each {|peer| $peer.name? }
    let candidates = $others | append $local | uniq | sort
    if ($candidates | length) >= $count {
      let draft = mktemp --tmpdir-path /var/lib/idr-mesh/drafts "pyroscope-XXXXXX"
      {replaces: null, value: {version: 1, names: ($candidates | first $count)}}
      | to json | ^install -g idr-mesh -m 0640 /dev/stdin $draft
      mv --force $draft ($directory | path join proposals $"($key).json")
      return
    }
    sleep 1sec
  }
}

def raft-members [mesh_id: string, key: string, count: int, member: string] {
  let file = $"/run/idr-mesh/shared/($mesh_id)/($key).json"
  if not ($file | path exists) {
    ^systemd-notify --ready
    while not ($file | path exists) { sleep 1sec }
  }
  let group = (versioned $file).value
  if $group.version != 1 or ($group.names | uniq | length) != $count or ($group.names | length) != $count {
    error make {msg: "Pyroscope's recorded voters do not match the configured voter count"}
  }
  # An existing metastore keeps the voter set it bootstrapped with.
  let saved_file = "idr-raft-members.json"
  if ($saved_file | path exists) {
    let saved = open $saved_file
    if $saved.version != 2 or $saved.names != $group.names or $member not-in $saved.names {
      error make {msg: "Pyroscope's local voter list disagrees with the mesh"}
    }
  } else if $member in $group.names {
    {version: 2, names: $group.names} | to json | save --force $"($saved_file).tmp"
    mv --force $"($saved_file).tmp" $saved_file
  }
  $group.names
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
