def current [check: list<string>] {
  if ($check | is-empty) { return true }
  let result = run-external $check.0 ...($check | skip 1) "--json" | complete
  if $result.exit_code == 0 { return true }
  if $result.exit_code == 1 and ($result.stdout | from json | get generation) != null {
    print "A different GoAlert settings declaration is current."
    return false
  }
  error make {msg: "GoAlert settings declaration is not available yet."}
}

def main [plan: path] {
  let cfg = open $plan
  let root = $env.CREDENTIALS_DIRECTORY
  let check = $cfg.check
  if ($check | is-not-empty) {
    let inputs = $cfg.inputs | each {|name| $root | path join $name }
    run-external $check.0 seal ($check | last) $check.2 ...$inputs
  }
  if not (current $check) { return }

  for key in $cfg.environment {
    load-env { $key: (open --raw ($root | path join $key) | str replace --regex '\r?\n$' '') }
  }

  # Both CLI responses and the unredacted admin config can include credentials.
  let read = ^$cfg.binary get-config | complete
  if $read.exit_code != 0 { error make {msg: "Could not read GoAlert settings."} }
  let stored = $read.stdout | from json
  let next = $stored | merge deep --strategy overwrite (open $cfg.file)
  if $stored == $next or not (current $check) { return }
  let write = $next | to json --raw | ^$cfg.binary set-config | complete
  if $write.exit_code != 0 { error make {msg: "Could not update GoAlert settings."} }
}
