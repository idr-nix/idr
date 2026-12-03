# All callers hold publish.lock. Prepare receivers before switching DNAT and
# keep the old return path until established TCP connections have drained.
def prepare-links [profiles: path] {
  for dir in (glob /run/idr-mesh-publish/*) {
    let name = ($dir | path basename)
    let profile = ($profiles | path join $"($name).json")
    let state = ($dir | path join state.json)
    let applied = ($dir | path join applied)
    if ($"/run/idr-mesh-netns/($name)/namespace" | path exists) and ($profile | path exists) {
      if not ($state | path exists) or (^test $profile -ef $applied | complete).exit_code != 0 {
        rm --force $applied
        ^/etc/idr-mesh/bin/idr-mesh publish create-link -- $name $profile $state
        ^ln -sT $profile $applied
      }
    }
  }
}

def retire-links [] {
  mut draining = false
  for state in (glob /run/idr-mesh-publish/*/state.json) {
    let dir = ($state | path dirname)
    let name = ($dir | path basename)
    let profile = ($env.PWD | path join publish $"($name).json")
    if ($profile | path exists) { continue }
    let link = (open $state).state
    retire-udp $link
    let active = ([[family addr]; [ipv4 $link.workloadAddress4] [ipv6 $link.workloadAddress6]] | any {|item|
      [--orig-src --reply-src] | any {|tuple|
        list-flows [-p tcp -f $item.family $tuple $item.addr] | is-not-empty
      }
    })
    if $active {
      $draining = true
    } else {
      ^/etc/idr-mesh/bin/idr-mesh publish create-link -- $name $profile $state
      rm --force ($dir | path join applied)
    }
  }
  if $draining { touch draining } else { rm --force draining }
}

def commit-tables [tables: path, profiles: path, udp_map: path] {
  mkdir managed udp
  # Record each possible binding before the nft transaction so a retry can
  # release it even if the previous activation stopped immediately afterwards.
  let udp_file = ($env.PWD | path join udp ($udp_map | path basename))
  if not ($udp_file | path exists) {
    cp $udp_map udp-map.tmp
    ^mv -T udp-map.tmp $udp_file
  }
  let files = (glob ($tables | path join "*"))
  for file in $files { touch ("managed" | path join ($file | path basename)) }
  let removed = (glob managed/* | where {|file| not ($tables | path join ($file | path basename) | path exists) })
  mut rules = ($removed | each {|file| $"destroy table inet ($file | path basename)" })
  for file in $files {
    let name = ($file | path basename)
    if (^test $file -ef ("current" | path join $name) | complete).exit_code != 0 or (
      (^nft --terse list table inet $name | complete).exit_code != 0
    ) {
      $rules = ($rules | append [$"destroy table inet ($name)" $'include "($file)"'])
    }
  }
  $rules | to text | save --force rules
  ^nft -f rules
  for file in $removed { rm --force $file }
  ^ln -sfnT $tables current
  ^ln -sfnT $profiles publish
  for old in (glob udp/*) {
    if $old != $udp_file {
      prune-udp (open $old) (open $udp_file)
      rm $old
    }
  }
}
