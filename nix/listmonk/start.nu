def toml-fields [values: record] {
  # listmonk's TOML decoder rejects literal strings ending in a quote.
  $values | items {|key, value| $"($key) = ($value | to json --raw)" } | str join (char nl)
}

def "main configure" [file: path] {
  let settings = open --raw $file | from json
  # listmonk builds a lib/pq keyword DSN by concatenating the values verbatim.
  let db = $settings.db | items {|key, value|
    if $key in [host user password database] and $value != "" {
      let escaped = $value | str replace --all '\' '\\' | str replace --all "'" "\\'"
      [$key $"'($escaped)'"]
    } else {
      [$key $value]
    }
  } | into record
  $"[app]\n(toml-fields $settings.app)\n[db]\n(toml-fields $db)\n" | save --force $file
}

def "main start" [apply: path, plan: path, server: path, ...args: string] {
  ^$apply $plan
  exec $server ...$args
}

def "main reload" [apply: path, plan: path, pid: int] {
  # The mesh may announce a declaration while the launcher still waits for it.
  if ($"/proc/($pid)/exe" | path expand) == ("/proc/self/exe" | path expand) { return }
  let result = ^$apply $plan reload | complete
  if $result.exit_code != 0 {
    print --stderr $result.stderr
    exit 1
  }
  if ($result.stdout | str trim) == "changed" {
    kill --signal 1 $pid
  }
}

def main [] {}
