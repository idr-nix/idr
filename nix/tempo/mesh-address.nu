def main [ip: path, file: path] {
  let addresses = (^$ip -json -6 address show dev idr-mesh scope global
    | from json
    | get addr_info
    | flatten
    # iproute2 lists an address outside the filter as an empty object.
    | where prefixlen? == 128
    | get local)
  if ($addresses | length) != 1 {
    error make {msg: "Tempo needs one mesh IPv6 address on idr-mesh"}
  }
  let address = $addresses | first
  let resolve = {|value| if $value == "idr-mesh" { $address } else { $value } }
  let settings = (open --raw $file | from json
    | update memberlist.bind_addr { each $resolve }
    | update memberlist.join_members { str replace --regex '^idr-mesh:' $"[($address)]:" }
    | update server.grpc_listen_address { do $resolve $in })
  let member = if $settings.target in ["live-store" "backend-worker"] {
    let identity = open /run/idr-mesh/host/instance.json
    if $identity.version != 1 { error make {msg: "Unknown mesh instance name format."} }
    $identity.state
  }
  let settings = match $settings.target {
    "live-store" => ($settings
      | update live_store.ring.instance_id { str replace --regex '^idr-mesh-0$' $"tempo-($member)-0" }),
    "backend-worker" => ($settings
      | update backend_worker.ring.instance_addr { do $resolve $in }
      | update backend_worker.ring.instance_id { str replace --regex '^idr-mesh$' $"tempo-($member)" }),
    _ => $settings,
  }
  $settings | to json | save --force $file
}
