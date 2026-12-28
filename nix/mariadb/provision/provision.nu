# Reconciles the declared databases, logins and grants. The ledger
# idr_provision.accounts_v1 holds the accounts and grants that IDR manages, and
# records each before it is made. Nothing outside it is altered or revoked.
# SQL and password hashes reach the client through its standard input only.

const lease_file = "/run/idr-mesh/leases/mariadb-provision.json"
const ledger = [
  "CREATE DATABASE IF NOT EXISTS idr_provision"
  "CREATE TABLE IF NOT EXISTS idr_provision.accounts_v1 (login VARCHAR(128) NOT NULL, host VARCHAR(255) NOT NULL, granted JSON NOT NULL, PRIMARY KEY (login, host)) ENGINE=InnoDB CHARACTER SET utf8mb4 COLLATE utf8mb4_bin"
]

def epoch []: nothing -> int {
  (date now | into int) // 1_000_000_000
}

# Backquoted names take no backslash escapes.
def ident [name: string]: nothing -> string {
  "`" + ($name | str replace --all "`" "``") + "`"
}

def text [value: string]: nothing -> string {
  "_utf8mb4 X'" + ($value | encode utf-8 | encode hex) + "'"
}

def account [a: record]: nothing -> string {
  (ident $a.login) + "@" + (ident $a.host)
}

def when [condition: bool, statement: string]: nothing -> list<string> {
  if $condition { [$statement] } else { [] }
}

def sql [p: record, input: string]: nothing -> string {
  let result = $input | ^$p.client.0 ...($p.client | skip 1) | complete
  if $result.exit_code != 0 {
    # A syntax error quotes the statement, which can hold a password hash.
    error make {msg: ($result.stderr | str trim | str replace --all --regex '[*][0-9A-Fa-f]+' '*')}
  }
  $result.stdout
}

def digests [sha1sum: string, files: list<string>]: nothing -> list<string> {
  let result = ^$sha1sum ...$files | complete
  if $result.exit_code != 0 { error make {msg: "Could not hash the passwords."} }
  $result.stdout | lines | each {|line| $line | str substring 0..<40 }
}

# The verifiers of mysql_native_password: SHA1(SHA1(password)).
def native-hashes [sha1sum: string, dir: string, passwords: list<string>]: nothing -> list<string> {
  if ($passwords | is-empty) { return [] }
  mkdir $dir
  let files = $passwords | enumerate | each {|p|
    let file = $dir | path join $"($p.index)"
    $p.item | save --raw --force $file
    $file
  }
  for pair in (digests $sha1sum $files | zip $files) {
    $pair.0 | decode hex | save --raw --force $pair.1
  }
  let hashes = digests $sha1sum $files
  rm --recursive $dir
  $hashes | each {|hash| "*" + ($hash | str upcase) }
}

def prepare [p: record, plan: string]: nothing -> record {
  let declared = open --raw $plan | from json
  let checked = $declared.accounts | each {|a|
    $a | insert invalid ($a.password == "" or $a.password =~ '[[:cntrl:]]')
  }
  let valid = $checked | where {|a| not $a.invalid }
  let hashes = native-hashes $p.sha1sum ($plan | path dirname | path join "hash") ($valid | each {|a| $a.password })
  rm $plan
  let hashed = $valid | zip $hashes | each {|pair| $pair.0 | reject password | insert hash $pair.1 }
  # An invalid account stays declared: leaving it out would withdraw its login.
  let accounts = $hashed ++ ($checked | where {|a| $a.invalid } | each {|a| $a | reject password | insert hash "" })
  {
    databases: $declared.databases
    # The file of a previous password returns to the current one at expiry.
    accounts: ($accounts | each {|a|
      let superseded = (not $a.invalid) and ($accounts | any {|o| $o.client == $a.client and $o.login != $a.login and $o.hash == $a.hash })
      $a | insert superseded $superseded
    })
  }
}

def lease-until [p: record]: nothing -> any {
  if $p.check == null { return 99999999999 }
  let lease = try { open $lease_file } catch { null }
  if $lease == null or $lease.version? != 1 or not $lease.held { return null }
  let until = $lease.until | into int
  if (epoch) < $until { $until } else { null }
}

# The time until which this instance may write, or null.
def write-until [p: record]: nothing -> any {
  let until = lease-until $p
  if $until == null or $p.check == null { return $until }
  let answer = ^$p.check.0 ...($p.check | skip 1) | complete
  if $answer.exit_code == 0 { $until } else { null }
}

# The client stops at the first error, so that no statement starts after the
# lease has run out.
def write [p: record, statements: list<string>]: nothing -> bool {
  let until = write-until $p
  if $until == null { return false }
  let fence = "EXECUTE IMMEDIATE IF(UNIX_TIMESTAMP() < " + ($until | into string) + ", 'DO 0', 'SIGNAL SQLSTATE ''45000'' SET MESSAGE_TEXT = ''The provisioning lease expired''')"
  let fenced = $statements | each {|statement| [$fence $statement] } | flatten
  sql $p (([$p.session] ++ $fenced | str join ";\n") + ";\n")
  true
}

def step [p: record, item: string, statements: closure]: nothing -> record {
  try {
    let pending = do $statements
    let outcome = if ($pending | is-empty) {
      "unchanged"
    } else if (write $p $pending) {
      "changed"
    } else {
      "deferred"
    }
    {item: $item, outcome: $outcome, error: null}
  } catch {|e|
    {item: $item, outcome: "failed", error: $e.msg}
  }
}

def observe [p: record]: nothing -> record {
  let rows = sql $p $p.observe | from json --objects
  let kinds = $rows | each {|r| $r.kind } | uniq
  {
    synced: ("synced" in $kinds)
    ledger: ("ledger" in $kinds)
    databases: ($rows | where {|r| $r.kind == "database" } | each {|r| $r.name })
    accounts: ($rows | where {|r| $r.kind == "account" })
    grants: ($rows | where {|r| $r.kind == "grant" })
    owned: ($rows | where {|r| $r.kind == "owned" })
    sessions: ($rows | where {|r| $r.kind == "session" } | each {|r| $r.login })
  }
}

def remember [a: record, grants: list]: nothing -> string {
  let values = [$a.login $a.host ($grants | to json --raw)] | each {|value| text $value } | str join ", "
  "INSERT INTO idr_provision.accounts_v1 (login, host, granted) VALUES (" + $values + ") ON DUPLICATE KEY UPDATE granted = VALUES(granted)"
}

def privileges-on [grants: list, pattern: string]: nothing -> list {
  $grants | where {|g| $g.pattern == $pattern } | each {|g| $g.privileges } | flatten
}

def account-statements [a: record, seen: record]: nothing -> list<string> {
  let target = account $a
  let before = $seen.accounts | where {|x| $x.login == $a.login and $x.host == $a.host } | get 0?
  let owned = $seen.owned | where {|x| $x.login == $a.login and $x.host == $a.host } | get 0?
  if $before != null and $owned == null and not $a.adopt {
    error make {msg: "The account exists and is not managed by IDR. Set adopt on the client to take it over."}
  }
  if ($a.locked or $a.invalid) and ($before == null or $owned == null) { return [] }

  let recorded = if $owned == null { [] } else { $owned.grants }
  let grantee = "'" + $a.login + "'@'" + $a.host + "'"
  let held = $seen.grants | where {|g| $g.grantee == $grantee }
  let changes = $a.grants ++ $recorded | each {|g| $g.pattern } | uniq | each {|pattern|
    let want = privileges-on $a.grants $pattern
    let had = privileges-on $recorded $pattern
    let rows = $held | where {|g| $g.pattern == $pattern }
    let has = ($rows | each {|g| $g.privilege } | where {|x| $x != "USAGE" }) ++ (
      if ($rows | any {|g| $g.grantable == "YES" }) { ["GRANT OPTION"] } else { [] }
    )
    {
      on: ((ident $pattern) + ".*")
      intent: {pattern: $pattern, privileges: ($want ++ ($had | where {|x| $x not-in $want }))}
      grant: ($want | where {|x| $x not-in $has })
      revoke: ($has | where {|x| $x in $had and $x not-in $want })
    }
  }
  let intent = $changes | each {|c| $c.intent }
  let intended = $intent | to json --raw
  let unrecorded = $owned == null or $intended != ($recorded | to json --raw)
  let auth = $"IDENTIFIED VIA mysql_native_password USING '($a.hash)'"
  let outdated = $before != null and (not $a.invalid) and ($owned == null or $before.locked == "yes" or $before.plugin != "mysql_native_password" or $before.hash != $a.hash)
  let lock = $a.locked and $before.locked != "yes"
  let revokes = $changes | where {|c| $c.revoke | is-not-empty } | each {|c|
    $"REVOKE ($c.revoke | str join ', ') ON ($c.on) FROM ($target)"
  }
  let grants = $changes | where {|c| $c.grant | is-not-empty } | each {|c|
    $"GRANT ($c.grant | str join ', ') ON ($c.on) TO ($target)"
  }
  [
    ...(when $unrecorded (remember $a $intent))
    ...(when $lock $"ALTER USER ($target) ACCOUNT LOCK")
    ...(when ($before == null) $"CREATE USER ($target) ($auth)")
    ...$revokes
    ...$grants
    ...(when ((not $a.locked) and $outdated) $"ALTER USER ($target) ($auth) ACCOUNT UNLOCK")
    ...(when ($intended != ($a.grants | to json --raw)) (remember $a $a.grants))
  ]
}

def reconcile [p: record, declared: record, seen: record]: nothing -> list {
  let now = epoch
  let live = $declared.accounts | each {|a|
    $a | insert locked ($a.expires? != null and ($a.superseded or $now >= $a.expires))
  }
  let removed = $seen.owned | where {|o|
    not ($live | any {|a| $a.login == $o.login and $a.host == $o.host })
  } | each {|o| {login: $o.login, host: $o.host, adopt: false, hash: "", invalid: false, locked: true, grants: []} }
  let accounts = $live ++ $removed
  let apply = {|a| step $p $"account (account $a)" {|| account-statements $a $seen } }

  # Withdrawals do not wait for anything that can fail.
  let withdrawn = $accounts | where {|a| $a.locked } | each {|a| do $apply $a }
  let prepared = if $seen.ledger or ($accounts | is-empty) { [] } else { [(step $p "ledger" {|| $ledger })] }
  let databases = $declared.databases | where {|d| $d.name not-in $seen.databases } | each {|d|
    let charset = if $d.characterSet? == null { "" } else { $" CHARACTER SET ($d.characterSet)" }
    let collation = if $d.collation? == null { "" } else { $" COLLATE ($d.collation)" }
    step $p $"database (ident $d.name)" {|| [$"CREATE DATABASE IF NOT EXISTS (ident $d.name)($charset)($collation)"] }
  }
  let rejected = $accounts | where {|a| $a.invalid and (not $a.locked) } | each {|a|
    {item: $"password of (account $a)", outcome: "failed", error: "The password is empty or contains control characters. An existing managed login keeps its present password."}
  }
  let active = $accounts | where {|a| not $a.locked } | each {|a| do $apply $a }
  $withdrawn ++ $prepared ++ $databases ++ $rejected ++ $active
}

# Every member makes the same account for its collector, so this needs no lease.
def ensure-monitor [p: record, seen: record]: nothing -> record {
  let item = $"monitor (ident $p.monitor)"
  let found = $seen.accounts | where {|a| $a.login == $p.monitor and $a.host == "localhost" } | get 0?
  try {
    if $found == null {
      let target = account {login: $p.monitor, host: "localhost"}
      sql $p $"($p.session);\nCREATE USER IF NOT EXISTS ($target) IDENTIFIED VIA unix_socket WITH MAX_USER_CONNECTIONS 3;\n"
      return {item: $item, outcome: "changed", error: null}
    }
    if $found.plugin != "unix_socket" or ($found.hash | default "") != "" {
      error make {msg: "The account exists with another authentication and is left as it is."}
    }
    {item: $item, outcome: "unchanged", error: null}
  } catch {|e|
    {item: $item, outcome: "failed", error: $e.msg}
  }
}

# A lock refuses new connections only, and KILL reaches only this member. KILL
# matches the login name, so another usable account of that name prevents it.
def disconnect [p: record, seen: record]: nothing -> list {
  let logins = $seen.owned | each {|o| $o.login } | uniq | where {|login|
    let named = $seen.accounts | where {|a| $a.login == $login }
    $login in $seen.sessions and ($named | is-not-empty) and ($named | all {|a| $a.locked == "yes" })
  }
  if ($logins | is-empty) { return [] }
  let statements = $logins | each {|login| "KILL CONNECTION USER " + (account {login: $login, host: "%"}) + ";" }
  sql $p ($statements | str join "\n")
  $logins | each {|login| {item: $"sessions of (ident $login)", outcome: "changed", error: null} }
}

def pass [p: record, declared: record]: nothing -> record {
  let seen = observe $p
  if $p.galera and not $seen.synced { return {status: "standby", results: []} }
  let monitor = if $p.monitor == null { [] } else { [(ensure-monitor $p $seen)] }
  let writer = (write-until $p) != null
  let applied = $monitor ++ (if $writer { reconcile $p $declared $seen } else { [] })
  let after = if ($applied | any {|r| $r.outcome == "changed" }) { observe $p } else { $seen }
  let results = $applied ++ (disconnect $p $after)
  let outcomes = $results | each {|r| $r.outcome }
  let status = if "failed" in $outcomes {
    "failed"
  } else if (not $writer) or "deferred" in $outcomes {
    "standby"
  } else if "changed" in $outcomes {
    "applied"
  } else {
    "unchanged"
  }
  {status: $status, results: $results}
}

def pause [p: record, declared: record, status: string] {
  let now = epoch
  let idle = match $status {
    "failed" => 30
    "standby" => 60
    _ => 300
  }
  let expiries = $declared.accounts | where {|a| $a.expires? != null and $a.expires > $now } | each {|a| $a.expires }
  let wake = [($now + $idle)] ++ $expiries | math min
  while (epoch) < $wake {
    sleep 5sec
    if $status == "standby" and (lease-until $p) != null { return }
  }
}

def save-metrics [file: string, m: record] {
  let passes = $m.passes | items {|status, count| $"idr_mariadb_provision_passes_total{status=\"($status)\"} ($count)" }
  let lines = [
    "# TYPE idr_mariadb_provision_passes_total counter"
    ...$passes
    "# TYPE idr_mariadb_provision_seconds_total counter"
    $"idr_mariadb_provision_seconds_total ($m.seconds)"
    "# TYPE idr_mariadb_provision_last_pass_seconds gauge"
    $"idr_mariadb_provision_last_pass_seconds ($m.took)"
    "# TYPE idr_mariadb_provision_changes_total counter"
    $"idr_mariadb_provision_changes_total ($m.changes)"
    "# TYPE idr_mariadb_provision_failures gauge"
    $"idr_mariadb_provision_failures ($m.failures)"
    "# TYPE idr_mariadb_provision_last_success_timestamp_seconds gauge"
    $"idr_mariadb_provision_last_success_timestamp_seconds ($m.success)"
  ]
  ($lines | str join "\n") + "\n" | save --raw --force $"($file).new"
  mv --force $"($file).new" $file
}

def main [profile: path, plan: path] {
  let p = open --raw $profile | from json
  let declared = prepare $p $plan
  while not ($p.socket | path exists) { sleep 1sec }

  mut passes = {unchanged: 0, applied: 0, standby: 0, failed: 0}
  mut seconds = 0.0
  mut changes = 0
  mut success = 0
  mut reported = ""
  loop {
    let started = date now
    let result = try {
      pass $p $declared
    } catch {|e|
      {status: "failed", results: [{item: "server", outcome: "failed", error: $e.msg}]}
    }
    let took = ((date now) - $started) / 1sec
    let status = $result.status
    let changed = $result.results | where {|r| $r.outcome == "changed" } | each {|r| $r.item }
    let failures = $result.results | where {|r| $r.outcome == "failed" } | each {|r| {item: $r.item, error: $r.error} }

    let count = ($passes | get $status) + 1
    $passes = ($passes | update $status $count)
    $seconds = $seconds + $took
    $changes = $changes + ($changed | length)
    if $status in ["applied" "unchanged"] { $success = (epoch) }
    save-metrics $p.metrics {
      passes: $passes
      seconds: $seconds
      took: $took
      changes: $changes
      failures: ($failures | length)
      success: $success
    }

    # A lasting failure is reported once.
    let failing = $failures | to json --raw
    if ($changed | is-not-empty) or $failing != $reported {
      print ({event: "mariadb-provision", status: $status, changed: $changed, failures: $failures, seconds: $took} | to json --raw)
    }
    $reported = $failing
    pause $p $declared $status
  }
}
