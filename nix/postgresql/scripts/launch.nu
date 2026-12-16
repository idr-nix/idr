# Starts Patroni once the workload has its mesh address, which other members
# and clients reach it at, on data of the package's major only.
def main [configuration: path, pgdata: path, major: string, port: int, api_port: int, etcd_name: string, --mesh-name] {
  # Patroni would rewind or copy the leader again with the wrong programs.
  # The member stays down, and a rolling restart halts at it, while the
  # others serve.
  let version = $pgdata | path join PG_VERSION
  if ($version | path exists) {
    let found = open --raw $version | str trim
    if $found != $major {
      print --stderr $"($pgdata) holds data of PostgreSQL ($found), and idr.postgresql.package is PostgreSQL ($major). Deploy the package of ($found), and move to ($major) as the module's guide describes."
      exit 78
    }
  }
  # Patroni probes /version at startup and exits if DNS has no ready voter yet.
  while (^getent --no-addrconfig ahostsv6 $etcd_name | complete).exit_code != 0 {
    sleep 1sec
  }
  let address = mesh-address
  if $mesh_name {
    let identity = open /run/idr-mesh/host/instance.json
    if $identity.version != 1 { error make {msg: "Unknown mesh instance name format."} }
    $env.PATRONI_NAME = $identity.state
  }
  $env.PATRONI_RESTAPI_CONNECT_ADDRESS = $"[($address)]:($api_port)"
  $env.PATRONI_POSTGRESQL_CONNECT_ADDRESS = $"[($address)]:($port)"
  exec patroni $configuration
}

# The global address of the workload's idr-mesh interface, which the mesh
# gives it once it has registered the instance.
def mesh-address [] {
  loop {
    let found = open --raw /proc/net/if_inet6
      | lines
      | parse --regex '^(?<address>[0-9a-f]{32}) \S+ \S+ (?<scope>\S+) \S+\s+idr-mesh$'
      | where scope == "00"
    if ($found | is-not-empty) {
      return ($found.0.address | split chars | chunks 4 | each { str join } | str join ":")
    }
    sleep 1sec
  }
}
