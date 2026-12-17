# Tells the followers of files that a program has written anew, as root:
# reloads the files' reload targets, and restarts the units listed for their
# restart targets that began to start before the files were written. One that
# began since, as a workload's main unit that waited for the first, read them.
def main [settings: path] {
  let given = open $settings
  # Reloads come first: systemctl fails for a listed unit that is masked or
  # missing.
  if $given.reload != [] { ^systemctl --no-block try-reload-or-restart ...$given.reload }
  let written = $given.files | each {|file| ls --full-paths $file | get 0.modified } | math max
  let stale = $given.restart | where {|unit| (began $unit) < $written }
  if $stale != [] { ^systemctl --no-block try-restart ...$stale }
}

# When the unit last began to start; the epoch for one that has not.
def began [unit: string] {
  let shown = ^systemctl show --property=InactiveExitTimestamp --value --timestamp=us+utc $unit | str trim
  if $shown == "" { 0 | into datetime } else { $shown | str replace " UTC" " +0000" | into datetime --format "%a %Y-%m-%d %H:%M:%S%.6f %z" }
}
