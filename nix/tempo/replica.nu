def main [] {}

# Tempo exits when it cannot reach its object storage or, as a live-store,
# Kafka at startup.
def --wrapped "main run" [peers: string, tempo: path, ...args: string] {
  for id in ($peers | split row ",") { await-peer $id }
  exec $tempo ...$args
}

# Tempo tests the querier connection after its own services are running.
def "main started" [url: string, ...peers: string] {
  for id in $peers {
    let peer = open $"/run/idr-mesh/peers/($id).json"
    if $peer.version == 1 and ($peer.instances | is-empty) { return }
  }
  let response = ^curl -q --globoff --noproxy "*" --silent --max-time 2 $url | complete
  if $response.exit_code != 0 { exit 1 }
  let message = $response.stdout | str trim
  if $message != "ready" and not ($message | str starts-with "Query Frontend not ready: not ready: number of queriers connected") { exit 1 }
}
