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
    # Users can delete their own password. They then have no login, rather than
    # the known initial password, until a new initial hash is deployed.
    if ($state | where $it starts-with 'userPassword:' | length) > 1 {
      error make {msg: 'An LDAP user has more than one password'}
    }
    $passwords = $passwords | insert ($seed | first) $state
  }
  $passwords
}

# The password lines of a credential, and how many of its values hold no
# password and are left out: that costs only the login through them. The
# journal never tells what a secret holds.
def credential [account: string, file: string] {
  let reader = $file | str starts-with 'password-'
  # A reader's rotating password stays valid with its previous value.
  let previous = $env.CREDENTIALS_DIRECTORY | path join $"previous-($file)"
  let files = [($env.CREDENTIALS_DIRECTORY | path join $file)] | append (if $reader and ($previous | path exists) { $previous })
  let values = $files | each {|path|
    let content = open --raw $path
    # Content that is not UTF-8 is no string.
    if ($content | describe) == 'string' { $content | str trim --right --char "\n" } else { "" }
  } | uniq
  let lines = $values | each {|value|
    if not $reader {
      try { password-line $value } catch { null }
    } else if $value != "" and not ($value | str contains "\n") {
      password-line ($value | ^slappasswd -o module-load=argon2 -h '{ARGON2}' -T /dev/stdin | str trim)
    }
  }
  let unusable = ($values | length) - ($lines | length)
  if $unusable > 0 {
    let number = ($file | split row "-" | last | into int) + 1
    let expected = if $reader { 'one nonempty line' } else { 'an LDAP password hash' }
    print --stderr $"Left out password ($number) of ($account): its secret is not ($expected)"
  }
  {lines: $lines, unusable: $unusable}
}

def main [directory: path, config: path, suffix: string, server: path, url: string, volume?: path, ...check: string] {
  let template = open --raw $directory
  # The mesh proposes a declaration only once the unit is active. Do not
  # touch a newer directory while waiting for this candidate to catch up.
  if not ($check | is-empty) {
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
  let entries = $template | split row "\n\n" | each {|entry|
    let lines = $entry | lines
    let seeds = $lines | where $it starts-with 'idrPasswordSeed: '
    if not ($seeds | is-empty) {
      let state = $passwords | get -o ($seeds | first)
      if $state == null { return {unusable: 0, ldif: $entry} }
      return {unusable: 0, ldif: ($lines | where $it !~ '^(userPassword|pwdReset):' | append $state | str join "\n")}
    }
    let account = $lines | first | str replace "dn:: " "" | decode base64 | decode utf-8
    let rendered = $lines | each {|line|
      if ($line | str starts-with 'userPassword: ') { credential $account ($line | str replace "userPassword: " "") } else { {lines: [$line], unusable: 0} }
    }
    let output = $rendered | get lines | flatten
    # The object class of a reader requires a password.
    let omit = ($lines | any {|line| $line starts-with 'userPassword: password-'}) and not ($output | any {|line| $line starts-with 'userPassword:: '})
    {
      unusable: ($rendered | get unusable | math sum)
      ldif: (if not $omit { $output | str join "\n" })
    }
  }
  let ldif = $entries.ldif | compact | str join "\n\n"

  # A crash during import must never bring back a temporary password.
  if ("next" | path exists) { rm -r next }
  mkdir next/data
  do {
    cd next
    $ldif | ^slapadd -f $config -b $suffix
  }
  if not ($check | is-empty) { run-external $check.0 ...($check | skip 1) }
  if ("data" | path exists) {
    ^mv --exchange -T next/data data
  } else {
    mv next/data data
  }
  rm -r next
  let metrics = $env.RUNTIME_DIRECTORY | path join passwords.prom
  [
    "# HELP idr_ldap_unusable_passwords Declared passwords left out because their secrets are not valid."
    "# TYPE idr_ldap_unusable_passwords gauge"
    $"idr_ldap_unusable_passwords ($entries.unusable | math sum)\n"
  ] | str join "\n" | save --force $"($metrics).new"
  mv --force $"($metrics).new" $metrics
  exec $server ...["-d" "0" "-f" $config "-h" $url]
}
