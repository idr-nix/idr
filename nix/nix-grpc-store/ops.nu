# nix-grpc-store-ops: what an operator does with the nix-grpc-daemon
# workloads of a machine, as root. Workloads are named by their units, as
# /etc/nix-grpc-store/workloads.json lists them. Nothing here prints a secret.

def workloads [] {
  open /etc/nix-grpc-store/workloads.json
}

def workload [unit: string] {
  let all = workloads
  if $unit not-in ($all | columns) {
    error make {msg: $"No nix-grpc-store workload ($unit); there are: ($all | columns | str join ', ')"}
  }
  $all | get $unit
}

def main-pid [unit: string] {
  let pid = ^systemctl show $unit --property=MainPID --value | str trim | into int
  if $pid == 0 { null } else { $pid }
}

# A command in the workload's network namespace, where its ports are.
def inside [unit: string, command: list<string>] {
  let pid = main-pid $unit
  if $pid == null { return null }
  ^nsenter --target $pid --net -- ...$command | complete
}

# `check` is the command of the workload's own health check.
def health [unit: string, check: list<string>, service: string] {
  let answer = inside $unit ($check ++ [$"-service=($service)"])
  if $answer == null { "stopped" } else if $answer.exit_code == 0 { "serving" } else { "not serving" }
}

# The daemon's metrics as {name, labels, value}, when it serves them.
def metrics [unit: string, address] {
  if $address == null { return [] }
  let answer = inside $unit [curl "--silent" "--max-time" "3" "--noproxy" "*" $"http://($address)/metrics"]
  if $answer == null or $answer.exit_code != 0 { return [] }
  $answer.stdout | lines | where {|line| not ($line starts-with "#") and $line != "" } | each {|line|
    let parsed = $line | parse --regex '^(?<name>[a-zA-Z_:][a-zA-Z0-9_:]*)(\{(?<labels>[^}]*)\})? (?<value>\S+)'
    if ($parsed | is-empty) { null } else {
      let row = $parsed | first
      {name: $row.name, labels: ($row.labels? | default ""), value: ($row.value | into float)}
    }
  } | compact
}

def series [all, name: string] {
  $all | where name == $name | each {|row| {labels: $row.labels, value: $row.value} }
}

def last-drain [unit: string] {
  ^journalctl --unit $unit --output cat --grep '^event=drain_' --lines 1 --no-pager | complete | get stdout | lines | get --optional 0
}

# State of each workload, or of one: its unit, health, scheduler leadership
# and its last drain; with its metrics, also why it takes no builds and what
# it still holds. Without them, as when metricsListen is unset, those fields
# are null, not empty.
def "main status" [unit?: string] {
  let all = workloads
  let units = if $unit == null { $all | columns } else { [$unit] }
  let report = $units | each {|name|
    let w = workload $name
    let m = metrics $name $w.scrape
    let state = if $w.scrape == null { "off" } else if ($m | is-empty) { "unreadable" } else { "read" }
    let detail = if $state != "read" {
      {version: null, unavailable: null, inflight: null, scheduling: null, publish_failed: null, denied: null}
    } else {
      {
        version: (series $m "nix_grpc_build_info" | get labels | get --optional 0)
        unavailable: (series $m "nix_grpc_unavailable" | where value > 0 | get labels)
        inflight: (series $m "nix_grpc_inflight" | where value > 0)
        scheduling: (series $m "nix_grpc_sched")
        publish_failed: (series $m "nix_grpc_events_total" | where labels =~ 'kind="publish_failed"' | get value | reduce --fold 0 {|value, sum| $sum + $value })
        denied: (series $m "nix_grpc_denied_total" | where value > 0)
      }
    }
    {
      unit: $name
      roles: $w.roles
      active: (^systemctl is-active $name | complete | get stdout | str trim)
      serving: (health $name $w.health "")
      scheduler: (if "scheduler" in $w.roles { health $name $w.health "nix.scheduler" } else { null })
      metrics: $state
    } | merge $detail | insert last_drain (last-drain $name)
  }
  print ($report | to json)
}

# Take a workload out of service: it takes no new builds, finishes and
# publishes those that clients came for, within its stop budget, and stops.
def "main drain" [unit: string] {
  workload $unit | ignore
  ^systemctl stop $unit
  print (last-drain $unit | default "stopped")
}

# Restart a workload as a deployment would: it waits for its turn among the
# service's instances and drains first.
def "main restart" [unit: string] {
  workload $unit | ignore
  ^systemctl restart $unit
}

# End every call and session at once, without draining: for a credential or
# policy that must lose its effect now. Builds in progress are canceled and
# their clients go to other builders.
def "main cutoff" [unit: string] {
  workload $unit | ignore
  let pid = main-pid $unit
  if $pid != null {
    # Twice: the second cancels what the first lets finish.
    ^kill -TERM $pid | complete | ignore
    sleep 200ms
    if (main-pid $unit) == $pid {
      ^kill -TERM $pid | complete | ignore
    }
    # A workload that has stopped withdraws nothing, so its start needs no
    # turn among the service's instances.
    for _ in 1..150 {
      if (main-pid $unit) != $pid { break }
      sleep 200ms
    }
  }
  ^systemctl restart $unit
}

# Where a workload's durable roots are, whatever its nix-daemon: root keeps
# the links, and `--add-root` registers each with the daemon as an indirect
# root, which a daemon with a store of its own counts too.
def roots-directory [unit: string] {
  workload $unit | ignore
  "/nix/var/nix/gcroots/nix-grpc-store" | path join $unit
}

# A hidden name would escape `ls`, and with it `roots` and `export`.
def validate-root-name [name: string] {
  if not ($name =~ '^[A-Za-z0-9_-][A-Za-z0-9._-]*$') {
    error make {msg: "A root's name is a single component made of letters, digits and ._-, and does not begin with a dot"}
  }
}

def validate-store-path [path: string] {
  if not ($path =~ '^/nix/store/[0-9a-z]{32}-[^/]+$') {
    error make {msg: $"A root's target is a store path, not ($path)"}
  }
}

def backend [unit: string] { (workload $unit).store }

# A command, with its input, as the user that writes the store's logs: root
# for the machine's nix-daemon, or the daemon's own user for a daemon with a
# store of its own, so that root follows none of that user's links.
def as-log-owner [unit: string, command: list<string>] {
  let owner = (workload $unit).logOwner
  let prefix = if $owner == null { [] } else { [setpriv --reuid $owner --regid $owner --clear-groups --] }
  let full = $prefix ++ $command
  $in | run-external ($full | first) ...($full | skip 1)
}

def backup-cache [directory: string] {
  let path = $directory | path expand | path join "cache" | url encode --all | str replace --all "%2F" "/"
  $"file://($path)"
}

# Keep a store path, and what it needs, from the garbage collector, under a
# name, for a workload: a durable root, unlike the roots that calls hold while
# they run.
def "main pin" [unit: string, name: string, path: string] {
  validate-root-name $name
  let directory = roots-directory $unit
  mkdir $directory
  ^nix-store --store (backend $unit) --add-root ($directory | path join $name) --realise $path
}

def "main unpin" [unit: string, name: string] {
  validate-root-name $name
  rm --force ((roots-directory $unit) | path join $name)
}

def "main roots" [unit: string] {
  if not ((roots-directory $unit) | path exists) { print "[]"; return }
  print (ls --long (roots-directory $unit) | select name target | to json)
}

# The format of roots.json in a recovery set: `version`, and `roots`, each a
# `name` and the store path that it keeps, `target`.
const roots_version = 1

# Save the closures of the durable roots, their roots and the build logs of
# the store, as a recovery set in a directory: a binary cache that `nix copy`
# reads, with the roots' names. The paths are copied with their signatures;
# while it runs, the roots keep them from the garbage collector.
def "main export" [unit: string, directory: string] {
  let root_dir = roots-directory $unit
  let logs = (workload $unit).logs
  mkdir $directory
  let roots = if ($root_dir | path exists) { ls --long $root_dir | select name target } else { [] }
  if not ($roots | is-empty) {
    ^nix --extra-experimental-features nix-command copy --from (backend $unit) --to (backup-cache $directory) ...($roots | get target)
  }
  {version: $roots_version, roots: ($roots | update name {|row| $row.name | path basename })} | to json | save --force ($directory | path join "roots.json")
  if ($logs | path join "drvs" | path exists) {
    try {
      as-log-owner $unit [tar "--create" "--file" "-" "--directory" $logs "drvs"] | save --force --raw ($directory | path join "logs.tar")
    } catch {|error|
      # tar exits with 1 when something changed while it read it, as the logs
      # do while builds run: the archive is whole.
      if $error.exit_code? != 1 { error make $error.raw }
    }
  }
  print $"Saved ($roots | length) roots in ($directory)"
}

# Restore a recovery set into the workload's store: the paths, then their
# roots and logs. The workload's nix-daemon takes only paths with signatures
# that it trusts, unless --no-check-sigs is given, which a daemon of
# modules.service.nix-daemon takes only with `trusted`, as root is one of
# its clients. `nix store verify` checks
# their contents only: it would check signatures against the keys of
# /etc/nix/nix.conf, not those of that daemon.
def "main import" [unit: string, directory: string, --no-check-sigs] {
  let store = backend $unit
  let saved = open ($directory | path join "roots.json")
  let version = try { $saved | get version } catch { null }
  if $version != $roots_version {
    error make {msg: $"($directory)/roots.json has the format version ($version | default 'none'); this command reads version ($roots_version)."}
  }
  let roots = $saved.roots
  for root in $roots { validate-root-name $root.name; validate-store-path $root.target }
  let targets = $roots | each {|root| $root.target }
  let checks = if $no_check_sigs { ["--no-check-sigs"] } else { [] }
  if not ($targets | is-empty) {
    ^nix --extra-experimental-features nix-command copy --from (backup-cache $directory) --to $store ...$checks ...$targets
    ^nix --extra-experimental-features nix-command store verify --store $store --no-trust ...$targets --recursive
  }
  for root in $roots { main pin $unit $root.name $root.target }
  let saved_logs = $directory | path join "logs.tar"
  if ($saved_logs | path exists) {
    let logs = (workload $unit).logs
    as-log-owner $unit [mkdir "-p" $logs]
    open --raw $saved_logs | as-log-owner $unit [tar "--extract" "--no-same-owner" "--no-same-permissions" "--file" "-" "--directory" $logs "--skip-old-files" "drvs"]
  }
  print $"Restored ($roots | length) roots"
}

# Whether this machine's side is ready: each workload's nix-daemon answers on
# its socket. It asks neither the niks3 server nor the scheduler for anything.
def "main preflight" [] {
  let all = workloads
  let problems = $all | items {|name, w|
    let daemon = ^nix --extra-experimental-features nix-command store info --json --store $w.store | complete
    if $daemon.exit_code != 0 { $"($name): its nix-daemon at ($w.socket) does not answer" }
  } | compact
  if ($problems | is-empty) {
    print "ready"
  } else {
    $problems | each {|p| print --stderr $p }
    exit 1
  }
}

# Retire a workload: drain it, and with --remove-roots drop the durable roots
# kept for it. Its store paths stay until the garbage collector takes them;
# its configuration and identity go with the next deployment that removes
# it. --yes confirms.
def "main retire" [unit: string, --remove-roots, --yes] {
  workload $unit | ignore
  if not $yes {
    print --stderr $"This drains and stops ($unit)(if $remove_roots { ' and removes its durable roots' } else { '' }). Run again with --yes."
    exit 1
  }
  main drain $unit
  if $remove_roots and ((roots-directory $unit) | path exists) {
    rm --recursive --force (roots-directory $unit)
  }
  print $"($unit) is drained and stopped. Remove it from its role and deploy to revoke its registration and credentials."
}

def main [] {
  print "nix-grpc-store-ops status|drain|restart|cutoff|pin|unpin|roots|export|import|preflight|retire"
}
