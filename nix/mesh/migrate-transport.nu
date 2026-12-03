# Netd holds the workload lock. Keep the namespace and interface index for
# processes and sockets bound to the device, including when retrying a cutover.
def link [net: string] {
  let device = (^nsenter $net -- ip -j -d link show dev idr-mesh | from json | first)
  if $device.linkinfo?.info_kind? != "wireguard" {
    error make {msg: "Expected a WireGuard interface at idr-mesh"}
  }
  $device
}

def replace [pin: string, net: string] {
  if ("completed" | path exists) {
    print completed
    return
  }
  if not ("saved" | path exists) {
    mkdir staging
    let device = (link $net)
    [$device.ifindex $device.mtu] | str join (char nl) | save --force staging/link
    ^nsenter $net -- wg show idr-mesh listen-port out> staging/port
    ^nsenter $net -- ip address save dev idr-mesh out> staging/addresses
    for family in [4 6] {
      ^nsenter $net -- ip $"-($family)" route save table all dev idr-mesh out> $"staging/routes($family)"
    }
    ^nsenter $net -- sysctl -n -e net.ipv6.conf.idr-mesh.force_forwarding out> staging/forwarding
    ^mv -T staging saved
  }
  let saved = (open --raw saved/link | lines | each { into int })
  if (^nsenter $net -- ip link show dev idr-mesh | complete).exit_code == 0 {
    if (link $net).ifindex != $saved.0 {
      error make {msg: "The idr-mesh interface index changed during migration"}
    }
    ^nsenter $net -- ip link del dev idr-mesh
  }
  ^ip link add dev idr-mesh index $saved.0 mtu $saved.1 netns $pin type wireguard
  ^nsenter $net -- wg set idr-mesh listen-port (open --raw saved/port | str trim)
}

def restore [net: string] {
  open --raw saved/addresses | ^nsenter $net -- ip address restore
  for family in [4 6] {
    open --raw $"saved/routes($family)" | ^nsenter $net -- ip $"-($family)" route restore
  }
  let forwarding = (open --raw saved/forwarding | str trim)
  if $forwarding != "" {
    ^nsenter $net -- sysctl -qw $"net.ipv6.conf.idr-mesh.force_forwarding=($forwarding)"
  }
}

def main [action: string, name: string] {
  ^test /proc/self/ns/net -ef /run/netns/physical
  let pin = $"/run/idr-mesh-netns/($name)/namespace"
  let identity = (^stat -Lc '%d-%i' $pin | str trim)
  let state = ("/run/idr-physical/migration" | path join $name $identity)
  ^install -d -m 0700 $state
  cd $state
  let net = $"--net=($pin)"
  match $action {
    replace => { replace $pin $net }
    restore => { restore $net }
    finish => {
      touch completed
      rm --recursive saved
    }
    _ => { error make {msg: $"Unknown transport migration action: ($action)"} }
  }
}
