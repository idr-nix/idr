# The namespace can be up while the mesh is still registering its address.
def own-address [ip: path] {
  loop {
    let addresses = ^$ip -json -6 address show dev idr-mesh scope global
      | from json
      | get addr_info
      | flatten
      # iproute2 can include an empty object for an address outside the filter.
      | where prefixlen? == 128
      | get local
    if ($addresses | length) == 1 { return ($addresses | first) }
    if ($addresses | is-not-empty) { error make {msg: "Multiple mesh IPv6 addresses on idr-mesh"} }
    sleep 1sec
  }
}
