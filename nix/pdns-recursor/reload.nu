def main [directory: path, control: path] {
  let current = $directory | path join recursor.yml
  let next = $directory | path join next
  let saved = $directory | path join previous
  let old = open --raw $current | from json
  let new = open --raw $next | from json
  let actions = [
    (if $old.incoming != $new.incoming { "reload-acls" })
    (if $old.recursor != $new.recursor or $old.incoming.allow_notify_for? != $new.incoming.allow_notify_for? or $old.incoming.allow_notify_for_file? != $new.incoming.allow_notify_for_file? { "reload-zones" })
  ] | compact
  cp $current $saved
  mv --force $next $current
  for action in $actions {
    let result = ^$control $"--socket-dir=($directory)" $action | complete
    # reload-zones returns status zero even when the daemon rejects a zone.
    if $result.exit_code != 0 or ($result.stdout | str trim) != "ok" {
      mv --force $saved $current
      for prior in $actions {
        ^$control $"--socket-dir=($directory)" $prior | ignore
      }
      error make {msg: $"PowerDNS Recursor rejected ($action). See the service journal."}
    }
  }
  rm $saved
}
