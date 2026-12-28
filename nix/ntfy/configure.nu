
# Bad auth rows make upstream include the whole row in the error.
def validate-auth [settings: record] {
  if ($settings.database-url? | is-empty) and ($settings.auth-file? | is-empty) {
    error make {msg: "ntfy requires a nonempty authentication store to enforce access controls"}
  }
  let users = $settings.auth-users? | default [] | each {|line|
    let row = $line | split row ':' | each {str trim}
    if ($row | length) != 3 or $row.0 !~ '^[-_.+@a-zA-Z0-9]+$' or $row.1 !~ '^\$2[aby]\$([12]\d|3[01])\$[./A-Za-z0-9]{53}$' or $row.2 not-in [user admin] {
      error make {msg: 'Invalid ntfy auth-users entry, expected username:bcrypt-hash:role with cost at least 10'}
    }
    $row.0
  }
  if ($users | uniq | length) != ($users | length) {
    error make {msg: 'Each ntfy login must occur only once across users and settings.auth-users'}
  }
  for line in ($settings.auth-tokens? | default []) {
    let row = $line | split row ':' | each {str trim}
    if ($row | length) not-in [2 3] or $row.0 not-in $users or $row.1 !~ '^tk_[-_A-Za-z0-9]{29}$' {
      error make {msg: 'Invalid ntfy auth-tokens entry, expected an auth-users name and tk_ followed by 29 token characters'}
    }
  }
}

def "main validate" [binary: path, ...keys: string] {
  let names = ^$binary serve --help | lines | parse --regex '^\s+--(?<name>[a-z0-9-]+)' | get name
  for key in $keys {
    if $key not-in $names or $key in [help config debug trace no-log-dates] {
      error make {msg: $"Use the full hyphenated name of a server.yml option in idr.ntfy.settings: ($key)"}
    }
  }
}

def apply-logging [file: path, log: path] {
  let settings = open --raw $file | from json | reject --optional log-level log-level-overrides | merge (open --raw $log | from json)
  let next = $"($file).new"
  $settings | to json --raw | save --force $next
  mv --force $next $file
  $settings
}

def "main start" [binary: path, file: path, log: path, authority?: path] {
  let settings = open --raw $file | from json
  validate-auth $settings
  if $authority != null {
    let plan = open $authority
    let check = $plan.check
    let credentials = $plan.credentials | each {|name| $env.CREDENTIALS_DIRECTORY | path join $name }
    ^$check.0 seal ($check | last) $check.2 ...$credentials
    mut delay = 1sec
    loop {
      let result = run-external $check.0 ...($check | skip 1) | complete
      if $result.exit_code == 0 { break }
      print --stderr $result.stdout
      sleep $delay
      $delay = [($delay * 2) 30sec] | math min
    }
  }
  check-users $binary $file $settings
  apply-logging $file $log | ignore
  exec $binary serve --config $file
}

def "main reload" [file: path, log: path, pid: int] {
  # The launch script may still be waiting for the mesh declaration.
  if ($"/proc/($pid)/exe" | path expand) == ("/proc/self/exe" | path expand) { return }
  apply-logging $file $log | ignore
  kill --signal 1 $pid
}

def main [] {}
