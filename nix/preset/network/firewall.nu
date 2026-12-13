# Caller holds the physical firewall lock. Record ownership before a
# transaction so an interrupted deployment can still remove old tables.
def commit-tables [tables: path] {
  mkdir managed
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
}
