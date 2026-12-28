def option-line [key: string, value: any]: nothing -> string {
  let line = match ($value | describe) {
    "bool" => { if $value { $key } else { $"($key)=OFF" } }
    _ => {
      let text = $value | into string
      if ($text | str contains (char --integer 0)) {
        error make {msg: $"MariaDB option ($key) contains a null byte."}
      }
      let escaped = $text
        | str replace --all '\' '\\'
        | str replace --all '"' '\"'
        | str replace --all "\n" '\n'
        | str replace --all "\r" '\r'
      $key + '="' + $escaped + '"'
    }
  }
  # The server reads at most 4096 bytes at once and would parse the rest of
  # a longer line as another option.
  if ($line | str length --utf-8-bytes) > 4000 {
    error make {msg: $"MariaDB option ($key) is too long for an option file."}
  }
  $line
}

def write-options [input: path, output: path] {
  let groups = open --raw $input | from json
  let lines = $groups | items {|group, options|
    let lines = $options | items {|key, value|
      if ($value | describe --detailed | get type) == "list" {
        $value | each {|item| option-line $key $item }
      } else {
        [(option-line $key $value)]
      }
    } | flatten
    [("[" + $group + "]")] ++ $lines
  } | flatten
  ($lines | str join "\n") + "\n" | save --force $output
}

def entries [directory: path]: nothing -> list<string> {
  ls --all --short-names $directory | each {|entry| $entry.name }
}

# The system tables are built in .idr-new, which becomes .idr-ready once they
# are complete. No server has used either, so an interrupted attempt can be
# discarded or resumed without touching anything else in the data directory.
def initialize [cfg: record, config: path] {
  let new = $cfg.data | path join .idr-new
  let ready = $cfg.data | path join .idr-ready
  if not ($ready | path exists) {
    if (entries $cfg.data | any {|name| not ($name | str starts-with ".idr-") }) {
      error make {msg: $"Refusing to initialize MariaDB: ($cfg.data) already holds files. To adopt a restored database whose administrator is ($cfg.user), record it in .idr-mariadb.json there as version 1 and this user."}
    }
    rm --recursive --force $new
    mkdir $new
    (^$cfg.install
      $"--defaults-file=($config)"
      $"--basedir=($cfg.basedir)"
      $"--datadir=($new)"
      --auth-root-authentication-method=socket
      $"--auth-root-socket-user=($cfg.user)"
      --skip-test-db
      --force
      --wsrep-on=OFF)
    ^sync --file-system $cfg.data
    mv $new $ready
  }
  for name in (entries $ready) {
    mv ($ready | path join $name) ($cfg.data | path join $name)
  }
  ^sync --file-system $cfg.data
  if $cfg.hook == null {
    let marker = $cfg.data | path join .idr-mariadb.json
    {version: 1, user: $cfg.user} | to json | save --force $"($marker).new"
    ^sync $"($marker).new"
    mv --force $"($marker).new" $marker
    ^sync --file-system $cfg.data
  }
  rm --recursive $ready
}

def standalone-plan [cfg: record]: nothing -> record {
  let marker = $cfg.data | path join .idr-mariadb.json
  if not ($marker | path exists) {
    return {version: 1, action: "initialize", args: []}
  }
  let state = open --raw $marker | from json
  if $state.version != 1 {
    error make {msg: $"Unknown format version in ($marker)."}
  }
  if $state.user != $cfg.user {
    error make {msg: $"The administrator of this database is ($state.user). Set idr.mariadb.user to that name."}
  }
  if not ($cfg.data | path join mysql | path exists) {
    error make {msg: $"($cfg.data) was initialized but its system tables are missing. Restore the data."}
  }
  # The marker is written after the last move, so nothing is left in here.
  rm --recursive --force ($cfg.data | path join .idr-ready)
  {version: 1, action: "start", args: []}
}

def hook-plan [command: list<string>]: nothing -> record {
  let output = ^($command | first) ...($command | skip 1)
  let plan = $output | from json
  if $plan.version != 1 or $plan.action not-in ["start" "initialize" "join"] {
    error make {msg: "The MariaDB startup command returned an unknown plan."}
  }
  $plan
}

def "main render" [input: path, output: path] {
  write-options $input $output
}

def main [parameters: path] {
  let cfg = open --raw $parameters | from json
  let config = $cfg.runtime | path join my.cnf
  let settings = $cfg.runtime | path join settings.json
  write-options $settings $config
  rm $settings

  let plan = if $cfg.hook == null { standalone-plan $cfg } else { hook-plan $cfg.hook }
  let ready = $cfg.data | path join .idr-ready
  match $plan.action {
    "initialize" => { initialize $cfg $config }
    "start" => {
      if ($ready | path exists) {
        error make {msg: "Refusing to start MariaDB on an interrupted initialization."}
      }
    }
    "join" => {
      # The state transfer replaces the data. Only the unused system tables
      # of an own attempt are discarded here.
      rm --recursive --force $ready ($cfg.data | path join .idr-new)
    }
  }
  exec $cfg.server $"--defaults-file=($config)" ...$plan.args
}
