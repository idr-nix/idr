def number [device: path] {
  let info = ^stat -Lc '%F|%Hr %Lr' $device | str trim | split row '|'
  if $info.0 != "character special file" {
    error make {msg: $"($device) is not a character device"}
  }
  $info.1
}

# VFIO nodes of the assigned functions that are present.
def assigned [addresses: list<string>] {
  mut groups = []
  mut nodes = []
  for address in $addresses {
    let path = $"/sys/bus/pci/drivers/vfio-pci/($address)"
    if not ($path | path exists) { continue }
    let group = $"($path)/iommu_group" | path expand --strict | path basename
    if $group in $groups {
      error make {msg: $"Use bindOnlyDevices for companions in IOMMU group ($group)"}
    }
    $groups = $groups | append $group
    $nodes = $nodes | append ["vfio/vfio" $"vfio/($group)"]
    let cdevs = $"($path)/vfio-dev"
    if ($cdevs | path exists) {
      $nodes = $nodes | append (ls -s $cdevs | get name | each {|dev| $"vfio/devices/($dev)"})
    }
  }
  $nodes | uniq
}

# The worker's nodes are mounted over empty files, whose type find reports.
def vfio [dev: path] {
  if not ($"($dev)/vfio" | path exists) { return [] }
  ^find $"($dev)/vfio" -not -type d -printf 'vfio/%P\n' | lines
}

def clear [settings: record] {
  for node in ($settings.nodes | append vfio) {
    ^rm -rf ($settings.directory | path join $node)
  }
}

# runc can fall back to a host bind after a denied mknod. The labeller
# and handler change permissions on what they expect to be private nodes.
def "main verify-create" [directory: path, ...addresses: string] {
  let scratch = ^mktemp -d $"--tmpdir=($directory)" kubevirt.XXXXXXXX | str trim
  let target = $scratch | path join device
  try {
    let sev = if ("/dev/sev" | path exists) { ["sev"] } else { [] }
    for node in ([kvm net/tun vhost-net ...$sev] | append (assigned $addresses)) {
      ^mknod -m 000 $target c ...(number $"/dev/($node)" | split row ' ')
      ^unlink $target
    }
  } finally { rm -rf $scratch }
}

# The worker's init binds these nodes into its private /dev. KubeVirt changes
# their owner and mode, so they are separate from the nodes of the host.
def "main prepare" [settings: path] {
  let settings = open $settings
  let ids = open $settings.ids | get state
  if not $ids.userNamespace {
    error make {msg: "The ID reservation is for a worker without a user namespace"}
  }
  let owner = $ids.segments.0.host
  # A directory below the mount point would end up on the host's /run.
  ^mountpoint -q $settings.directory
  clear $settings
  for node in ($settings.nodes | append (assigned $settings.addresses)) {
    let target = $settings.directory | path join $node
    mkdir ($target | path dirname)
    ^mknod -m 0600 $target c ...(number $"/dev/($node)" | split row ' ')
    ^chown $"($owner):($owner)" $target
    ^chmod 0660 $target
  }
}

def "main clear" [settings: path] { clear (open $settings) }

# A device that was bound again after the worker's start can have left its
# number to another one. Absent devices do not keep the runtime down.
def "main verify" [settings: path] {
  let settings = open $settings
  let dev = $"/proc/(open $settings.runtime | get init.pid)/root/dev"
  for node in $settings.nodes {
    if (number $"($dev)/($node)") != (number $"/dev/($node)") {
      error make {msg: $"/dev/($node) changed. Drain the worker and restart it."}
    }
  }
  let inside = vfio $dev
  let host = vfio /dev | each {|node| {node: $node, number: (number $"/dev/($node)")}}
  for node in $inside {
    let holder = $host | where number == (number $"($dev)/($node)") | get node
    if $holder == [] {
      print --stderr $"/dev/($node) of this worker no longer exists on the host"
    } else if $holder != [$node] {
      error make {msg: $"/dev/($node) of this worker is now ($holder | str join ', ') on the host. Drain the worker and restart it."}
    }
  }
  for node in (assigned $settings.addresses) {
    if $node not-in $inside {
      print --stderr $"Drain and restart the worker to use /dev/($node)"
    }
  }
}

def main [] {}
