# slapcat emits password values as base64, including any history. Keep only
# the password state, keyed by the identity and the deployed initial hash.
def previous [config: path, suffix: string] {
  if not ("data" | path exists) { return {} }
  if not ("data/data.mdb" | path exists) {
    error make {msg: 'Missing database in the existing LDAP directory'}
  }
  let dump = ^slapcat -f $config -b $suffix -o ldif-wrap=no | complete
  if $dump.exit_code != 0 or ($dump.stdout | is-empty) { error make {msg: 'Cannot read the previous LDAP directory'} }
  mut passwords = {}
  for entry in ($dump.stdout | split row "\n\n") {
    let lines = $entry | lines
    let seed = $lines | where $it starts-with 'idrPasswordSeed: '
    if ($seed | is-empty) {
      if 'objectClass: idrPasswordAccount' in $lines {
        error make {msg: 'Missing initial password fingerprint'}
      }
      continue
    }
    let state = $lines | where $it =~ '^(userPassword|pwdHistory|pwdReset|pwdChangedTime):'
    if ($state | where $it starts-with 'userPassword:: ' | length) != 1 {
      error make {msg: 'Incomplete LDAP password state'}
    }
    $passwords = $passwords | insert ($seed | first) ($state | str join "\n")
  }
  $passwords
}

def main [directory: path, config: path, suffix: string, server: path, url: string, volume?: path, ...check: string] {
  let template = open --raw $directory
  # The mesh proposes a declaration only once the unit is active. Do not
  # touch a newer directory while waiting for this candidate to catch up.
  if $volume != null {
    # The host can already have recorded a rotation while this process
    # still holds the previous systemd credential snapshot.
    let credentials = $template | lines | where $it starts-with 'userPassword: ' | sort | each {|line|
      $env.CREDENTIALS_DIRECTORY | path join ($line | str replace "userPassword: " "")
    }
    run-external $check.0 seal ($check | last) $directory ...$credentials
    for attempt in 1..10 {
      let result = run-external $check.0 ...($check | skip 1) | complete
      if $result.exit_code == 0 { break }
      if $attempt == 10 { error make {msg: 'LDAP declaration is not current'} }
      sleep 1sec
    }
  }
  cd ($volume | default ".")
  let passwords = previous $config $suffix
  # Finish rendering first. A failing pipeline can otherwise give slapadd a valid prefix.
  let ldif = $template | split row "\n\n" | each {|entry|
    let lines = $entry | lines
    let seeds = $lines | where $it starts-with 'idrPasswordSeed: '
    if not ($seeds | is-empty) {
      let state = $passwords | get -o ($seeds | first)
      if $state == null { return $entry }
      return ($lines | where $it !~ '^(userPassword|pwdReset):' | append $state | str join "\n")
    }
    $lines | each {|line|
      if not ($line | str starts-with 'userPassword: ') { return $line }
      let file = $line | str replace "userPassword: " ""
      let value = open --raw ($env.CREDENTIALS_DIRECTORY | path join $file) | str trim --right --char "\n"
      if ($file | str starts-with 'password-') {
        let previous = $env.CREDENTIALS_DIRECTORY | path join $"previous-($file)"
        let values = if ($previous | path exists) {
          [$value (open --raw $previous | str trim --right --char "\n")] | uniq
        } else { [$value] }
        $values | each {|password|
          if ($password | is-empty) or ($password | str contains "\n") {
            error make {msg: 'An LDAP reader password must be one nonempty line'}
          }
          password-line ($password | ^slappasswd -o module-load=argon2 -h '{ARGON2}' -T /dev/stdin | str trim)
        } | str join "\n"
      } else {
        password-line $value
      }
    } | str join "\n"
  } | str join "\n\n"

  # A crash during import must never bring back a temporary password.
  if ("next" | path exists) { rm -r next }
  mkdir next/data
  do {
    cd next
    $ldif | ^slapadd -f $config -b $suffix
  }
  if $volume != null { run-external $check.0 ...($check | skip 1) }
  if ("data" | path exists) {
    ^mv --exchange -T next/data data
  } else {
    mv next/data data
  }
  rm -r next
  exec $server ...["-d" "0" "-f" $config "-h" $url]
}
