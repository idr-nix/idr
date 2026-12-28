def fill [field: string, sample: bool]: any -> any {
  let val = $in
  if $sample {
    match ($field | str lowercase) {
      "key_file" => { return "check.key" }
      "cert_file" | "ca_file" => { return "check.crt" }
    }
  }
  match ($val | describe --detailed | get type) {
    "record" => {
      if ($val | columns) == ["@idr-secret@"] {
        let path = $val | get "@idr-secret@"
        if $field =~ '(?i)(_file$|^creds$|^credentials$)' { return $path }
        if $sample { return "placeholder" }
        let value = open --raw $path | str replace --regex '\r?\n$' ""
        if ($value | is-empty) { error make {msg: $"Empty NATS credential in ($path)"} }
        $value
      } else {
        $val | items {|key, item| [$key ($item | fill $key $sample)] } | into record
      }
    }
    "list" => {
      if $field == "users" {
        # At expiry previousOf reverts to the current secret. Withdraw
        # the old login as well, including on a server that starts later.
        let now = (date now | into int) // 1_000_000_000
        return ($val | each {|item|
          let expires = $item."@idr-expires@"?
          if $expires == null {
            $item | fill $field $sample
          } else if $sample or $now < $expires {
            $item | reject "@idr-expires@" | fill $field $sample
          }
        })
      }
      $val | each --keep-empty {|item| $item | fill $field $sample }
    }
    _ => $val
  }
}

# Switching JetStream off on reload tears down the metadata group.
# Do not infer retirement from an omitted account or an empty volume.
def guard-store [cfg: record, settings: record] {
  let file = $cfg.state | path join .idr-jetstream.json
  let durable = if $cfg.cluster != null and $cfg.cluster.jetstream {
    $cfg.durable | insert cluster {
      id: $cfg.cluster.id
      name: $settings.cluster.name
      member: $settings.server_name
    }
  } else {
    $cfg.durable
  }
  if ($file | path exists) {
    let old = nats-read $file
    if $durable == $old { return }
    if $old.cluster? != $durable.cluster? {
      error make {msg: "Keep this JetStream store with the original mesh ID, member and cluster name."}
    }
    if ($durable | is-empty) or $durable.operator != $old.operator or $durable.system != $old.system or ($old.accounts | any {|name| $name not-in $durable.accounts }) {
      error make {msg: "Retire JetStream accounts and migrate their data before disabling them or changing the account model."}
    }
  } else if $durable.cluster? != null and ($cfg.state | path join jetstream | path exists) {
    error make {msg: "Cannot bootstrap a managed cluster from an unidentified JetStream store."}
  }
  if ($durable | is-not-empty) {
    $durable | to json | save --force $"($file).new"
    ^$cfg.sync $"($file).new"
    mv --force $"($file).new" $file
    ^$cfg.sync $cfg.state
  }
}

def config-time [monitor: string] {
  http get --raw --max-time 2sec $"http://($monitor)/varz" | from json | get config_load_time
}

def main [action: string, template: path, server: path, pid?: int] {
  let cfg = open --raw $template | from json
  let sample = $action == "validate"
  let file = $cfg.runtime | path join server.conf
  mut settings = $cfg.settings | fill "" $sample
  if $cfg.cluster != null {
    let generated = match $action {
      "validate" => { cluster-sample $cfg.cluster }
      "start" => { cluster-settings $cfg.cluster }
      "reload" => {
        # Keep this invocation's seeds. Gossip discovers live members.
        let current = open --raw $file | from json
        {server_name: $current.server_name, cluster: ($current.cluster | select listen advertise routes)}
      }
    }
    $settings = $settings | merge deep $generated
  }
  if $sample {
    $settings | to json --raw | save check.conf
    ^$server -t -c check.conf
    return
  }

  # Validate privately. A parser error can repeat the value it rejected.
  let next = $"($file).new"
  $settings | to json --raw | save --force $next
  let check = ^$server -t -c $next | complete
  if $check.exit_code != 0 {
    error make {msg: $"NATS rejected ($next). Check it privately with ($server) -t -c ($next)."}
  }
  guard-store $cfg $settings
  mv --force $next $file
  if $action == "reload" {
    let before = config-time $settings.http
    kill --signal 1 $pid
    for _ in 1..200 {
      sleep 50ms
      if (config-time $settings.http) != $before { return }
    }
    error make {msg: "NATS did not confirm its configuration reload. Check the server journal."}
  }
}
