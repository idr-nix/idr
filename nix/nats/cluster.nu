def nats-read [file: path] {
  let record = open $file
  if $record.version != 1 { error make {msg: $"Unknown format of ($file)"} }
  $record
}

def nats-routes [vars: record, name: string, seeds: list<string>] {
  {
    server_name: $name
    cluster: {
      listen: $"[::]:($vars.routePort)"
      advertise: $"($name).($vars.id).mesh:($vars.routePort)"
      routes: ($seeds | each {|host| $"nats-route://($host):($vars.routePort)" })
    }
  }
}

def cluster-sample [vars: record] {
  nats-routes $vars node-1 [$"node-2.($vars.id).mesh"]
}

def cluster-settings [vars: record] {
  let name = (nats-read /run/idr-mesh/host/instance.json).state
  let members = (nats-read $"/run/idr-mesh/peers/($vars.id).json").members
  let saved = $vars.state | path join .idr-nats-peers.json
  let returning = $saved | path exists
  # A fresh JetStream member must not form a separate quorum with other
  # newcomers. Returning members must find one another before readiness.
  mut peers = $members
    | where {|m| $m.registered? != false and $m.name? != null and $m.name != $name and ($returning or (not $vars.jetstream) or $m.state == "ready") }
    | each {|m| $m.name }
  if $returning {
    $peers = $peers | append (nats-read $saved).names | uniq
  }
  let domain = $"($vars.id).mesh"
  let seeds = if ($peers | is-empty) {
    let founder = $"/run/idr-mesh/shared/($vars.id)/nats-founder.json"
    while not ($founder | path exists) { sleep 1sec }
    [$"((nats-read $founder).value).($domain)"]
  } else {
    $peers | each {|peer| $"($peer).($domain)" }
  }
  # The recorded seeds may retire while this server is stopped or joining.
  nats-routes $vars $name ($seeds | append $domain)
}
