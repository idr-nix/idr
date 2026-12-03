# Identify both ends before modifying or deleting a link left by an earlier run.
def check-pair [net: string] {
  let root = "/sys/class/net/idr-physical"
  let peer = (^nsenter $net ip -j -d link show dev idr-root | from json | first)
  if (open --raw ($root | path join address) | str trim) != "02:69:64:72:00:01" or (
    $peer.linkinfo?.info_kind? != "veth" or $peer.address != "02:69:64:72:00:02" or
    $peer.ifindex != (open --raw ($root | path join iflink) | into int) or
    $peer.link_index? != (open --raw ($root | path join ifindex) | into int)
  ) {
    error make {msg: "Unrelated interface named idr-physical or idr-root"}
  }
}

def ensure-rule [family: string, rule: list<string>] {
  if (^ip $family rule show ...$rule | str trim | is-empty) {
    ^ip $family rule add ...$rule
  }
}

def main [action: string, settings: path] {
  let cfg = (open $settings)
  let net = $"--net=($cfg.namespace)"
  let exists = ("/sys/class/net/idr-physical" | path exists)
  if $action == "down" {
    if $exists {
      check-pair $net
      ^ip link del dev idr-physical
    }
    for route in $cfg.routes {
      ^ip $route.family rule del pref 32768 ipproto udp table 4271 | complete | ignore
      ^ip $route.family rule del pref 4271 from $route.address table 4271 | complete | ignore
    }
    return
  }
  if not $exists {
    touch /run/idr-physical-firewall/root-link
    ^ip link add idr-physical address 02:69:64:72:00:01 type veth peer name idr-root address 02:69:64:72:00:02 netns $cfg.namespace
  }
  check-pair $net
  touch /run/idr-physical-firewall/root-link
  for route in $cfg.routes {
    let flags = if $route.family == "-6" { [nodad] } else { [] }
    ^nsenter $net ip addr replace $"($route.gateway)/($route.prefix)" dev idr-root ...$flags
    ^ip addr replace $"($route.address)/($route.prefix)" dev idr-physical ...$flags
  }
  ^nsenter $net ip link set idr-root up
  ^ip link set idr-physical group 4271 up
  for route in $cfg.routes {
    ^ip $route.family route replace default via $route.gateway dev idr-physical table 4271
    ensure-rule $route.family [pref "4271" from $route.address table "4271"]
    # A wildcard UDP listener can reply without selecting a source. Use the
    # publish link after ordinary routes, subject to physical's forwarding policy.
    let udp = [pref "32768" ipproto udp table "4271"]
    if $cfg.udp {
      ensure-rule $route.family $udp
    } else {
      ^ip $route.family rule del ...$udp | complete | ignore
    }
    let default = [default via $route.gateway dev idr-physical metric "4271"]
    if $cfg.internet {
      ^ip $route.family route replace ...$default
    } else {
      ^ip $route.family route del ...$default | complete | ignore
    }
  }
}
