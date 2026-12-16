def main [base: string, owner: string, token: string, image: string, settings: string, namespace: string] {
  let root = $"($base)/root"
  let stamp = open $"($base)/owner.json"
  let net = ^stat -Lc '%d:%i' /proc/self/ns/net | str trim
  if $stamp.version != 2 or $stamp.owner != $owner or $stamp.identity != $token or $stamp.net != $net {
    error make {msg: $"Wrong Cilium namespace or owner for ($base)"}
  }
  if $namespace in [root physical] and (open --raw /proc/sys/net/ipv4/conf/all/rp_filter | str trim) != '0' {
    error make {msg: "Cilium requires net.ipv4.conf.all.rp_filter=0. Use a private namespace or configure the machine's reverse-path policy explicitly."}
  }
  if (^stat -Lc '%d:%i' $"($root)/sys/fs/bpf" | str trim) != $stamp.bpf {
    error make {msg: $"Cilium bpffs changed at ($base)"}
  }
  let spec = open $settings
  let config = $spec.settings
  for mount in [{path: sys, fs: sysfs} {path: sys/fs/bpf, fs: bpf}] {
    if (^findmnt -n -M $"($root)/($mount.path)" -o FSTYPE | str trim) != $mount.fs {
      error make {msg: $"Wrong filesystem at ($mount.path)"}
    }
  }
  let slice = (open --raw /proc/self/cgroup | lines | where {|s| $s starts-with '0::/'} | first | str substring 3.. | path dirname)
  if not ($slice | str ends-with '.slice') or $slice in [/system.slice /user.slice /machine.slice] {
    error make {msg: $"Expected a worker cgroup, got ($slice)"}
  }
  cd $root
  mkdir cgroup var/lib tmp
  ^mount --bind $"/sys/fs/cgroup($slice)" cgroup
  # cilium/ebpf treats each entry except vmlinux as a module name. Linux
  # 7.4 also publishes .extra files. Keep the original mount private so
  # the filtered view cannot propagate back over the targets of its links.
  if ("sys/kernel/btf/vmlinux.extra" | path exists) {
    mkdir btf
    ^mount -o bind,ro --make-private sys/kernel/btf btf
    let files = ls -s btf | get name | where {|name| not ($name | str ends-with ".extra") }
      | each {|name| $"/btf/($name)" }
    let view = mktemp -d
    ^ln -s -t $view ...$files
    ^mount -o bind,ro $view sys/kernel/btf
  }
  if $spec.tokenFile != null {
    # A file bind would retain the preceding inode after atomic renewal.
    let dir = $spec.tokenFile | path dirname
    if ($dir | path type) != dir or (^stat -c '%u:%a' $dir | str trim) !~ '^0:2?[057]00$' or (
      ($spec.tokenFile | path type) != file or (ls -a $dir | length) != 1
    ) {
      error make {msg: $"Expected a private root-owned directory containing only the agent token at ($dir)"}
    }
    mkdir auth/agent-token
    ^mount -o bind,ro $dir auth/agent-token
  }
  # The agent chmods its scripts and generates feature headers in the library.
  rm -rf etc var/lib/cilium config
  ^cp -a $"($image)/etc" etc
  ^cp -a $"($image)/var/lib/cilium" var/lib/cilium
  ^cp -L /etc/resolv.conf etc/resolv.conf
  ^cp -L /etc/hosts hosts
  ^ln -sfn /hosts etc/hosts
  for path in [bin sbin lib lib64 var/run] {
    if ($"($image)/($path)" | path type) == symlink {
      ^ln -sfn (^readlink $"($image)/($path)" | str trim) $path
    }
  }
  mkdir config
  $config | items {|name, value| $value | save --raw $"config/($name)" } | ignore
  for address in ($stamp.node.nodeIPs? | default []) {
    let key = if $address =~ ':' { 'ipv6-node' } else { 'ipv4-node' }
    $address | save --raw $"config/($key)"
  }
  exec chroot $root /usr/bin/env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin $"K8S_NODE_NAME=($stamp.node.nodeName)" /usr/bin/cilium-agent --config-dir=/config
}
