# Keeps the certificates of a workload: asks step-ca for each that is missing
# or asked for otherwise, and for the next when a third of its life has passed.
# While step-ca gives none, the files keep the last. It ends once none is
# missing. With --wait, for which the workload's start waits, it leaves the next
# ones alone and gives up on missing ones after a minute and a half.
def main [settings: path, --wait] {
  let given = open $settings
  retire $given
  let until = (date now) + 90sec
  loop {
    # An attempt can take a minute.
    report $given (missing $given)
    for it in $given.certificates {
      if $wait and (date now) > $until { break }
      let held = held $it
      if $held == null or not $wait and (now) >= $held.renew_at {
        try { obtain $it } catch {|error| print --stderr $"certificate ($it.key): ($error.msg)" }
      }
    }
    let missing = missing $given
    report $given $missing
    if $missing == [] { return }
    if $wait and (date now) > $until {
      print --stderr $"No certificate yet for ($missing | str join ', ')"
      return
    }
    sleep (if $wait { 3sec } else { 10sec })
  }
}

def missing [given: record]: nothing -> list<string> {
  $given.certificates | where {|it| (held $it) == null } | get key
}

# For the alert on a certificate that step-ca does not give.
def report [given: record, missing: list<string>] {
  try {
    [
      "# HELP idr_certificate_held Whether the workload holds the requested certificate from step-ca."
      "# TYPE idr_certificate_held gauge"
      ...($given.certificates | each {|it| $"idr_certificate_held{certificate=\"($it.key)\"} ($it.key not-in $missing | into int)" })
      ""
    ] | str join "\n" | save --force $"($given.metrics).new"
    ^mv --no-target-directory $"($given.metrics).new" $given.metrics
  } catch {|error| print --stderr $"Cannot report certificates: ($error.msg)" }
}

def now []: nothing -> int {
  date now | format date "%s" | into int
}

# Removes the certificates that left the settings.
def retire [given: record] {
  let directories = $given.certificates | get directory
  for entry in (ls $given.directory | where type == dir and name not-in $directories) { rm --recursive $entry.name }
}

# The record of the certificate in the files, if it was asked for like this
# and those who trust the root still accept it.
def held [it: record] {
  let current = $it.directory | path join current
  if ([record.json key.pem pair.pem] | any {|name| not ($current | path join $name | path exists) }) { return }
  let record = open --raw ($current | path join record.json) | from json
  if $record.version == 1 and $record.request == $it.request and (verify $it ($current | path join cert.pem)).exit_code == 0 { $record }
}

def verify [it: record, chain: string]: nothing -> record {
  ^openssl verify -CAfile $it.root -untrusted $chain $chain | complete
}

def must [what: string]: record -> string {
  let result = $in
  if $result.exit_code != 0 {
    error make {msg: $"($what): ($result.stdout + $result.stderr | lines | where {|line| $line !~ ' INFO ' } | last 3 | str join ' ')"}
  }
  $result.stdout
}

def obtain [it: record] {
  let address = ^ip -json -6 address show dev idr-mesh scope global | complete | must "the mesh address" | from json | get 0.addr_info.0.local
  let work = mktemp --directory
  try {
    # The account only lasts for this certificate. step-ca proves the address,
    # not the account, and each of its instances has accounts of its own.
    with-env {LEGO_CA_CERTIFICATES: $it.root} {
      (^timeout 60 lego run --path $work --server $it.url --accept-tos --email idr@mesh.invalid --key-type ec256 --http-timeout 10
        --http --http.address $"[($address)]:($it.port)" --domains $address) | complete | must "step-ca gave none" | ignore
    }
    let chain = glob $"($work)/certificates/*.crt" | where {|file| not ($file | str ends-with ".issuer.crt") } | first
    let key = glob $"($work)/certificates/*.key" | first
    verify $it $chain | must "step-ca's certificate does not lead to the root" | ignore
    let ends = ^openssl x509 -in $chain -noout -enddate | complete | must "its end" | str trim | str replace "notAfter=" "" | into datetime | format date "%s" | into int
    install $it (open --raw $chain) (open --raw $key) {
      version: 1
      request: $it.request
      renew_at: ((now) + ($ends - (now)) // 3)
    }
    print $"certificate ($it.key) until ($ends * 1_000_000_000 | into datetime | format date '%+')"
  } catch {|error|
    rm --recursive $work
    error make {msg: $error.msg}
  }
  rm --recursive $work
}

# The directory's group reads its files, which take it from the directory.
# The link changes to the new files all at once, and only then root's unit
# is told, which watches the last file.
def install [it: record, chain: string, key: string, record: record] {
  let next = date now | format date "%Y%m%d%H%M%S%f"
  let made = $it.directory | path join $next
  mkdir $made
  $chain | save --raw ($made | path join cert.pem)
  $key | save --raw ($made | path join key.pem)
  $chain + $key | save --raw ($made | path join pair.pem)
  $record | to json | save ($made | path join record.json)
  # A power loss leaves the last files or whole new ones behind the link.
  ^sync -f $made
  let link = $it.directory | path join current
  ^ln --symbolic --force --no-dereference $next $"($link).new"
  ^mv --no-target-directory $"($link).new" $link
  for entry in (ls $it.directory | where type == dir and name != $made) { rm --recursive $entry.name }
  $next | save --force ($it.directory | path join .renewed)
}
