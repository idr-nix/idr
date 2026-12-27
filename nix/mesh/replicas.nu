# The replicas that this machine's mesh knows of a mesh ID, also those that are
# down, each with the address of its `port`. `pid` is the main process of the
# replica on this machine. The script that includes this defines `fail`.
def mesh-replicas [pid: string, mesh_id: string, port: int] {
  let read = {|name|
    let content = ^nsenter --target $pid --mount cat $"/run/idr-mesh/($name).json" | from json
    if $content.version != 1 { fail $"Unknown format of the mesh's file ($name).json." }
    $content
  }
  # An unregistered entry without a name is an earlier instance of a replica
  # that has returned under its name.
  (do $read $"peers/($mesh_id)").members
  | where {|member| $member.name? != null or $member.registered? != false }
  | each {|member| $member.name? | default $member.address }
  | append (do $read "host/instance").state
  | sort
  | each {|name|
    let host = if ($name | str contains ":") { $"[($name)]" } else { $"($name).($mesh_id).mesh" }
    {name: $name, address: $"($host):($port)"}
  }
}
