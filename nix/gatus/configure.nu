def fill [field: string, sample: bool]: any -> any {
  let value = $in
  if $sample {
    match $field {
      "certificate-file" => { return "check.crt" }
      "private-key-file" => { return "check.key" }
    }
  }
  match ($value | describe --detailed | get type) {
    "record" => {
      if ($value | columns) == ["@idr-secret@"] {
        let path = $value | get "@idr-secret@"
        if $field in ["certificate-file" "private-key-file"] { return $path }
        if $sample {
          if ($field | str ends-with "url") { return "https://example.invalid/" }
          return "secret"
        }
        open --raw $path | decode utf-8 | str replace --regex '\r?\n$' ""
      } else {
        $value | items {|key, inner| [$key ($inner | fill $key $sample)] } | into record
      }
    }
    "list" => { $value | each --keep-empty {|inner| $inner | fill $field $sample } }
    _ => $value
  }
}

def render [] {
  # Gatus expands environment variables before parsing YAML, even inside
  # quoted strings. Preserve literal dollars in secrets and regular expressions.
  to json --raw | str replace --all '$' '\u0024'
}

def stage-passfile [fields: list, file: path, passfile: path] {
  let escaped = $fields | each {|field| $field | into string | str replace --all '\' '\\' | str replace --all ':' '\:' }
  let login = ($escaped | take 4 | str join ':') + ':'
  # Gatus can reconnect as the old role until its next 30-second poll.
  # Preserve distinct entries across another reload in that window.
  let overlap = if ($passfile | path exists) and ($file | path exists) {
    let old = open --raw $passfile | lines
    let recent = (ls -D $file | get 0.modified) > ((date now) - 1min)
    (if $recent { $old } else { $old | take 1 }) | where {|row| not ($row | str starts-with $login) }
  } else { [] }
  [($login + ($escaped | last))] | append $overlap | str join (char nl) | save --force $"($passfile).new"
}

def main [action: string, template: path, guard: path] {
  let sample = $action == "validate"
  let cfg = open --raw $template | from json | fill "" $sample
  let file = if $sample { "check.yaml" } else { $env.GATUS_CONFIG_PATH }
  let next = $"($file).new"
  let passfile = $"($file).pgpass"
  let db = $cfg.postgresql?
  let fields = if $db.password? != null {
    [($db.host | str replace --all --regex '^\[|\]$' '') $db.port $db.database $db.user $db.password]
  } else { [] }
  let useFile = not $sample and ($fields | is-not-empty) and ($fields | all {|field| ($field | into string) !~ '[\r\n]' })
  mut settings = $cfg.settings
  if $db != null {
    let password = if $db.password? == null or $useFile { "" } else { $":($db.password | url encode --all)" }
    let url = $"postgres://($db.user | url encode --all)($password)@($db.host):($db.port)/($db.database | url encode --all)?sslmode=($db.sslmode)"
    $settings = $settings | upsert storage.path $url
    if $useFile {
      stage-passfile $fields $file $passfile
      $settings.storage.path = $"($url)&passfile=($passfile | url encode --all)"
    }
  }

  let candidate = if $useFile { $settings | update storage.path $"($settings.storage.path).new" } else { $settings }
  $candidate | render | save --force $next
  if $sample {
    ^$guard --check $next
    return
  }
  if $action == "reload" {
    ^$guard $next $file
  } else {
    ^$guard $next
  }
  if $useFile {
    # lib/pq reads the passfile on every new connection. Only replace it
    # after the guard has authenticated with the new password.
    let body = $settings | render
    mv --force $"($passfile).new" $passfile
    # TLS keys can change behind a stable file name.
    if $action == "reload" and $body !~ '"private-key-file"' and $body == (open --raw $file | decode utf-8) {
      rm $next
      return
    }
    $body | save --force $next
  }
  if $action == "reload" {
    # The watcher compares modification and load times in whole seconds.
    touch --modified --timestamp ((date now) + 1sec) $next
  }
  mv --force $next $file
}
