# The upstream all-state cleanup would also delete unrelated lxc* devices.
def devices [] {
  ^ip -j link show | from json | get ifname | where {|dev|
    $dev in [cilium_host cilium_net cilium_vxlan cilium_geneve cilium_wg0]
  }
}

# Cilium's iptables chains and their jump rules survive a daemon exit.
# Remove only the rules and chains that belong to this namespace's agent.
def chains [remove: bool] {
  for tool in [iptables-nft ip6tables-nft iptables-legacy ip6tables-legacy] {
    let save = $"($tool)-save"
    let restore = $"($tool)-restore"
    let result = ^$save | complete
    if $result.exit_code != 0 { error make {msg: $"($save) failed: ($result.stderr)"} }
    let rules = $result.stdout | lines | split list COMMIT
    for table in $rules {
      let names = $table
        | where {|line| $line =~ '^:(OLD_)?CILIUM_[a-zA-Z_]+ '}
        | each {|line| $line | split row ' ' | first | str substring 1.. }
      if ($names | is-empty) { continue }
      if not $remove { error make {msg: $"Cilium already manages ($tool) in this namespace"} }
      let start = $table | where {|line| $line starts-with '*'} | first
      let jumps = $table
        | where {|line| $line starts-with '-A ' and ($line | split row ' ' | last) in $names and $line =~ 'cilium-feeder:'}
        | each {|line| $line | str replace '-A ' '-D '}
      let flush = $names | each {|name| $"-F ($name)"}
      let delete = $names | each {|name| $"-X ($name)"}
      [$start ...$jumps ...$flush ...$delete COMMIT ''] | str join (char nl) | ^$restore --noflush
    }
  }
}

def identity [path: path] {
  ^stat -Lc '%d:%i' $path | str trim
}

def tc-state [...args: string] {
  let result = ^tc -j ...$args | complete
  if $result.exit_code != 0 { error make {msg: $"Cannot inspect traffic control: ($result.stderr)"} }
  $result.stdout | from json
}

# The loader deletes ingress qdiscs and can replace clsact filters. Only
# reserve a device after checking it. With automatic selection or wildcard
# filters all underlay devices are potential candidates.
def traffic-control [selected: list, mode: string] {
  let internal = devices
  for q in (tc-state qdisc show) {
    if $q.kind not-in [ingress clsact] or $q.dev in $internal { continue }
    if ($selected | is-not-empty) and $q.dev not-in $selected { continue }
    if $q.kind == ingress {
      if $mode == release { continue }
      error make {msg: $"Existing ingress qdisc on ($q.dev)"}
    }
    for direction in [ingress egress] {
      let filters = tc-state filter show dev $q.dev $direction
      for f in ($filters | where {|f| 'options' in $f}) {
        let prefix = if $direction == ingress { "cil_from" } else { "cil_to" }
        let bpf = $f.kind == 'bpf' and $f.options.handle? == '0x1'
        let owned = $bpf and $f.options.bpf_name? == $"($prefix)_netdev-($q.dev)"
        # With automatic device selection the scan includes live Pod
        # veths. Their filters belong to endpoint restoration and CNI DEL.
        if $mode == restart and $bpf and $f.options.bpf_name? == $"($prefix)_container-($q.dev)" { continue }
        if $mode == release {
          if $owned {
            ^tc filter del dev $q.dev $direction pref $f.pref protocol $f.protocol handle $f.options.handle bpf
          }
        } else if $mode == claim or not $owned {
          error make {msg: $"Existing ($direction) filter on ($q.dev)"}
        }
      }
    }
  }
}

def local-address [address: string] {
  let result = ^ip -j address show to $address scope global | complete
  if $result.exit_code != 0 or ($result.stdout | from json | is-empty) {
    error make {msg: $"Node address ($address) is not assigned in the worker namespace"}
  }
  ($result.stdout | from json | first).addr_info.0.local
}

def family [address: string] {
  if $address =~ ':' { 'ipv6' } else { 'ipv4' }
}

def worker [config: record] {
  let path = $config.identityFile
  if $path == null { return {nodeName: $config.nodeName, server: $config.server, staticIPs: $config.staticIPs} }
  if ($path | path type) != file or (^stat -c '%u:%a' $path | str trim) !~ '^0:[0-7][0145][0145]$' {
    error make {msg: $"Expected a root-owned identity file without group or other write access at ($path)"}
  }
  let node = open --raw $path | from json --strict
  if ($node | columns | sort) != [nodeIPs nodeName version] or ($node.version | describe) != 'int' or $node.version != 1 or (
    ($node.nodeName | describe) != string or $node.nodeName !~ '\A[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.[0-9a-f]{12}\.mesh\z'
  ) or ($node.nodeIPs | describe) !~ '^list<' {
    error make {msg: $"Expected version 1, canonical mesh nodeName and nodeIPs in ($path)"}
  }
  let families = $node.nodeIPs | each {|address|
    if ($address | describe) != string or $address !~ '\A([0-9]+(\.[0-9]+){3}|[0-9a-fA-F]*:[0-9a-fA-F:]+)\z' {
      error make {msg: $"Invalid node address in ($path)"}
    }
    local-address $address | ignore
    family $address
  }
  if ($families | sort) != $config.families {
    error make {msg: $"Expected one node IP per enabled Cilium address family in ($path)"}
  }
  $node | insert server $config.server | insert identityFile $path
}

def inspect [base: string, settings: string, retireNamespace: any] {
  let stamp = $"($base)/owner.json"
  let saved = open $stamp
  let spec = open $settings
  let node = worker $spec
  if 'node' in $saved and $saved.node.nodeName != $node.nodeName {
    error make {msg: $"($base) still belongs to Node ($saved.node.nodeName). To rename the Node, drain it and set identityFile to a new path"}
  }
  # Under claim.lock, reserve runtime names against other starting agents
  # and against stopped agents that still own pinned state.
  for path in (glob /run/idr-cilium/*/owner.json) {
    if $path == $stamp { continue }
    let other = (open $path).node?
    if $other != null and $other.server == $node.server and $other.nodeName == $node.nodeName {
      error make {msg: $"Cilium Node ($node.nodeName) already belongs to ($path)"}
    }
  }
  let config = $spec.settings
  let names = ($config.devices? | default '' | split row ',')
  let links = ^ip -j link show | from json | get ifname
  let exact = $config.force-device-detection? != 'true' and ($names | all {|name| $name in $links})
  let selected = if $exact { $names } else { [] }
  if 'selected' in $saved {
    traffic-control $saved.selected restart
  } else {
    traffic-control $selected claim
  }
  let verified = ($saved.verified? | default false) and $saved.node? == $node
  $saved | upsert node $node | upsert verified $verified | upsert selected ($saved.selected? | default $selected)
    | upsert retireNamespace $retireNamespace | to json | save -f $"($stamp).new"
  mv -f $"($stamp).new" $stamp
}

# Cilium reads InternalIPs once, overriding the configured addresses. Do
# the API request outside claim.lock. A failed attempt must not make a
# subsequent restart treat the new assignment as verified.
def verify [base: string, kubeconfig: string, kubectl: string] {
  let stamp = $"($base)/owner.json"
  let saved = open $stamp
  if $saved.verified { return }
  let name = $saved.node.nodeName
  let result = ^$kubectl --kubeconfig $kubeconfig --request-timeout=5s get --raw $"/api/v1/nodes/($name)" | complete
  if $result.exit_code != 0 { error make {msg: $"Cannot verify InternalIPs for ($name): ($result.stderr)"} }
  let current = $result.stdout | from json
  let fixed = $saved.node.staticIPs?
  let addresses = if $fixed == null { $saved.node.nodeIPs } else { $fixed | values }
  let requested = $addresses | each {|ip| local-address $ip } | sort
  let published = $current.status.addresses? | default [] | where type == InternalIP
    | each {|a| $a.address } | where {|ip| $fixed == null or (family $ip) in $fixed } | sort
  if $current.metadata.name != $name or $published != $requested {
    error make {msg: $"Waiting for kubelet to publish InternalIPs ($requested) for ($name), currently ($published)"}
  }
  $saved | update verified true | to json | save -f $"($stamp).new"
  mv -f $"($stamp).new" $stamp
}

def start [base: string, owner: string, token: string] {
  # Keep host-visible pins even while IDR re-establishes the namespace.
  let host = [--mount=/proc/1/ns/mnt --]
  let stamp = $"($base)/owner.json"
  let net = $"($base)/net"
  let bpf = $"($base)/bpf"
  let sys = $"($base)/sys"
  let record = {version: 2, owner: $owner, identity: $token, net: (identity /proc/self/ns/net)}
  ^install -d -m 0700 /run/idr-cilium $base $"($base)/root" $"($base)/run/cni"
  mkdir $bpf $sys
  if ($stamp | path exists) {
    let saved = open $stamp
    if ($saved | reject -o bpf selected retireNamespace node verified) != $record {
      error make {msg: $"Stale Cilium mounts in ($base)"}
    }
    if 'bpf' in $saved {
      ^test $net -ef /proc/self/ns/net
      ^mountpoint -q $sys
      if (identity $bpf) != $saved.bpf { error make {msg: $"Cilium bpffs changed at ($bpf)"} }
      return
    }
  } else {
    if (devices | is-not-empty) { error make {msg: "Existing Cilium devices in this namespace"} }
    chains false
    for path in [$bpf $sys $net] {
      if (^mountpoint -q $path | complete).exit_code == 0 { error make {msg: $"Unowned mount at ($path)"} }
    }
    $record | to json | save -f $"($stamp).new"
    mv $"($stamp).new" $stamp
  }
  if (^mountpoint -q $net | complete).exit_code != 0 {
    touch $net
    ^nsenter ...$host mount --bind /proc/self/ns/net $net
  }
  for m in [{path: $bpf, type: bpf} {path: $sys, type: sysfs}] {
    if (^mountpoint -q $m.path | complete).exit_code != 0 {
      ^nsenter ...$host mount -t $m.type $m.type $m.path
    }
  }
  $record | insert bpf (identity $bpf) | to json | save -f $"($stamp).new"
  mv $"($stamp).new" $stamp
}

def release [base: string] {
  let saved = open $"($base)/owner.json"
  if $saved.net != (identity /proc/self/ns/net) { error make {msg: "Cilium namespace changed"} }
  let bpf = $"($base)/bpf"
  if (identity $bpf) != $saved.bpf or (^findmnt -n -M $bpf -o FSTYPE | str trim) != 'bpf' {
    error make {msg: $"Refusing to release an unowned bpffs at ($bpf)"}
  }
  if 'selected' in $saved {
    chains true
    traffic-control $saved.selected release
    # Routing rules of the L7 proxy
    for family in ['-4' '-6'] {
      for rule in [
        [pref 9 fwmark '0x200/0xf00' table 2004]
        [pref 10 fwmark '0xa00/0xf00' table 2005]
        [pref 10 fwmark '0xb00/0xf00' table 2005]
      ] {
        if (^ip $family -j rule show ...$rule | from json | is-not-empty) { ^ip $family rule delete ...$rule }
      }
    }
  }
  # A clone in another mount namespace can outlive the host mount.
  ^find $bpf -xdev -mindepth 1 -delete
  if 'selected' not-in $saved { return }
  for device in (devices) {
    if $device in (devices) { ^ip link delete dev $device }
  }
}

def main [action: string, path: string, arg?: string, token?: string] {
  if $action == start { start $path $arg $token; return }
  if $action == inspect { inspect $path $arg $token; return }
  if $action == verify { verify $path $arg $token; return }
  if $action == release { release $path; return }
  let plan = open $path
  for stamp in (glob /run/idr-cilium/*/owner.json) {
    let base = $stamp | path dirname
    let saved = open $stamp
    if $saved.version != 2 { error make {msg: $"Unknown Cilium state in ($stamp)"} }
    let wanted = $plan.owners | get -o $saved.owner
    if $wanted != null and $wanted.identity == $saved.identity {
      if $action == apply and ($"($base)/root" | path exists) {
        ^cp -L $wanted.hosts $"($base)/root/hosts.new"
        mv -f $"($base)/root/hosts.new" $"($base)/root/hosts"
      }
      continue
    }
    if $saved.retireNamespace? != null {
      if $plan.namespaces == null {
        error make {msg: $"Keep the network NixOS module imported through retirement of ($saved.retireNamespace) for ($saved.owner)"}
      }
      if $saved.retireNamespace in $plan.namespaces {
        error make {msg: $"Remove private namespace ($saved.retireNamespace) together with ($saved.owner) to retire its IPsec or IPIP state, or deploy with --boot and reboot"}
      }
    }
    # idr.drain checks only active services. An inactive owner with pins
    # must first be resumed so the outgoing runtime can prove it drained.
    let active = (^systemctl is-active --quiet $saved.owner | complete).exit_code == 0
    if $action == check {
      if not $active and 'bpf' in $saved { error make {msg: $"Start ($saved.owner) before withdrawing its datapath"} }
      continue
    }
    if $active { error make {msg: $"Cilium still owns ($base)"} }
    if 'bpf' in $saved {
      ^nsenter $"--net=($base)/net" -- $arg release $base
      $saved | reject bpf | to json | save -f $"($stamp).new"
      mv -f $"($stamp).new" $stamp
    }
    for name in [bpf sys net] {
      let mount = $base | path join $name
      if (^mountpoint -q $mount | complete).exit_code == 0 { ^umount $mount }
    }
    rm -rf $"($base)/root" $"($base)/run" $stamp
  }
}
