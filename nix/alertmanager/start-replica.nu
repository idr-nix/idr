# The wrapped rest parameter preserves --flag=value when it is untyped.
def --wrapped main [ip: path, port: int, binary: path, ...args] {
  loop {
    let addresses = (^$ip -j -6 address show dev idr-mesh scope global
      | from json | get -o 0.addr_info | default [] | where {|address| $address.prefixlen? == 128 })
    match $addresses {
      [] => { sleep 500ms }
      [$address] => {
        let endpoint = $"[($address.local)]:($port)"
        exec $binary $"--cluster.listen-address=($endpoint)" $"--cluster.advertise-address=($endpoint)" ...$args
      }
      _ => { error make {msg: "Alertmanager needs one global IPv6 /128 address on idr-mesh."} }
    }
  }
}
