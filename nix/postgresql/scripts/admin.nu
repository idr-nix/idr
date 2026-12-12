# Runs a program of a PostgreSQL member as the service's user, in the
# member's network, with its configuration and credentials: `psql` as
# `postgres` by default, `patronictl`, `pgbackrest` or another program of
# the package. It works while the member is stopped too. `upgrade [system]`
# moves a stopped member's data to the major of the configuration that the
# machine boots next, or of `system`.
def --wrapped main [
  service: string # The member's service, as in system.services.
  ...arguments: string # The program, unless the first starts with `-`, and its arguments.
] {
  let member = member $service "/etc"
  let named = ($arguments | is-not-empty) and not ($arguments.0 | str starts-with "-")
  if $named and $arguments.0 == "upgrade" {
    upgrade $service $member ($arguments | get 1? | default /nix/var/nix/profiles/system)
    return
  }
  let program = if $named { $arguments.0 } else { "psql" }
  let rest = if $named { $arguments | skip 1 } else { $arguments }
  let terminal = if (is-terminal --stdin) and (is-terminal --stdout) { "--pty" } else { "--pipe" }
  exec systemd-run --quiet --wait --collect $terminal ...(unit-flags $service $member) -- $program ...$rest
}

def member [service: string, etc: path] {
  let file = $etc | path join system-services $service postgresql.json
  if not ($file | path exists) {
    error make {msg: $"($service) is no PostgreSQL member in ($etc)."}
  }
  open $file
}

def unit-flags [service: string, member: record] {
  let unit = $"($service).service"
  let shown = {|property| ^systemctl show $unit $"--property=($property)" --value | str trim }
  let environment = do $shown Environment
  # systemd finds the program in the member's PATH only when told to.
  let path = $environment | split row " " | where ($it | str starts-with "PATH=") | first | str substring 5..
  # Not the member's runtime directory, which the transient unit would
  # remove when it stops. The state directory holds what a program writes
  # to its working directory, as pg_upgrade does.
  let properties = [
    "DynamicUser=yes"
    $"User=($member.instance)"
    $"StateDirectory=($member.instance)"
    $"WorkingDirectory=/var/lib/($member.instance)"
    $"SupplementaryGroups=(do $shown SupplementaryGroups)"
    $"NetworkNamespacePath=/run/idr-mesh-netns/($service)/namespace"
    $"BindReadOnlyPaths=(do $shown BindReadOnlyPaths)"
    $"InaccessiblePaths=(do $shown InaccessiblePaths)"
    $"Environment=($environment)"
    $"ExecSearchPath=($path)"
  ]
  let settings = $member.environment | items {|name, value| $"--setenv=($name)=($value)" }
  [...($properties | each { $"--property=($in)" }) ...$settings]
}

# A command as the member's user, which fails when it does.
def --wrapped as-member [service: string, member: record, ...command: string] {
  ^systemd-run --quiet --wait --collect --pipe ...(unit-flags $service $member) -- ...$command
}

# pg_upgrade --link from the running configuration's package to the next
# one's, on the stopped member that led last; the replicas copy it again
# once it leads. The old data stays beside the new until the operator
# removes it, and a failure restores it.
def upgrade [service: string, member: record, system: path] {
  if (^systemctl is-active --quiet $"($service).service" | complete).exit_code == 0 {
    error make {msg: $"Stop ($service) on every member, the leader last, before the upgrade."}
  }
  let next = member $service ($system | path join etc)
  let found = open --raw ($member.pgdata | path join PG_VERSION) | str trim
  if $found != $member.major or ($next.major | into int) <= ($found | into int) {
    error make {msg: $"($member.pgdata) holds PostgreSQL ($found), the running configuration has PostgreSQL ($member.major) and ($system) PostgreSQL ($next.major). Deploy the new package with --boot first."}
  }
  # A stopped replica can share the leader’s timeline but is shut down in recovery.
  # A stopped member stays listed until its key expires.
  let running = as-member $service $member patronictl list --format json | from json | where State != "stopped"
  if ($running | is-not-empty) {
    error make {msg: $"Members of ($service) still run, or have not been gone for Patroni's ttl: ($running | get Member | str join ', '). Stop them first, or wait."}
  }
  let history = as-member $service $member patronictl history --format json | from json
  let latest = ($history | get --optional TL | default [] | append 0 | math max) + 1
  let control_data = as-member $service $member $"($member.bin)/pg_controldata" -D $member.pgdata
    | lines
  if not ($control_data | any { $in =~ '^Database cluster state:\s+shut down$' }) {
    error make {msg: "Upgrade only a cleanly stopped primary."}
  }
  let timeline = $control_data | parse "Latest checkpoint's TimeLineID:{timeline}" | get timeline.0 | str trim | into int
  if $timeline != $latest {
    error make {msg: $"($member.pgdata) is on timeline ($timeline), and the cluster's latest is ($latest): upgrade on the member that led last."}
  }
  let previous = $"($member.pgdata)-($found)"
  if ($previous | path exists) {
    error make {msg: $"($previous) already exists. Move it aside before upgrading."}
  }
  as-member $service $member mv -T $member.pgdata $previous
  try {
    as-member $service $member $"($next.bin)/initdb" -D $member.pgdata -U postgres ...$next.initdb
    as-member $service $member $"($next.bin)/pg_upgrade" --link -U postgres -b $member.bin -B $next.bin -d $previous -D $member.pgdata
    let dynamic = $previous | path join patroni.dynamic.json
    if ($dynamic | path exists) { as-member $service $member cp $dynamic $member.pgdata }
  } catch {
    as-member $service $member rm -rf $member.pgdata
    # Once linking started, pg_upgrade has renamed the old pg_control.
    let control = $previous | path join global pg_control
    if ($"($control).old" | path exists) { as-member $service $member mv $"($control).old" $control }
    as-member $service $member mv $previous $member.pgdata
    error make {msg: $"The upgrade failed, and ($member.pgdata) holds the data of PostgreSQL ($found) again."}
  }
  # Removal can succeed even if the client loses its connection. Never
  # roll back automatically after this point.
  try {
    $"($member.scope)\nYes I am aware\n" | as-member $service $member patronictl remove $member.scope
  } catch {
    error make {msg: $"Data upgraded to ($next.major). Keep every member stopped. Check patronictl list and remove the old cluster with idr-postgresql ($service) patronictl remove ($member.scope) if still present, then deploy this member first."}
  }
  print $"($member.pgdata) holds PostgreSQL ($next.major), and ($previous) the data of PostgreSQL ($found). Deploy this machine again, and then the replicas as the module's guide describes."
}
