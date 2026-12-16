# Repeats the runs that ended because the API was unavailable (status 75)
# or that wait for bootstrap's part of the declaration or for images on the
# workers, and a start that a failed requirement prevented, until none is
# left. A refusal stays until a deployment.
def main [service: string, service_report: path, pass: string, pass_report: path] {
  mut delay = 30sec
  loop {
    sleep $delay
    let units = [(state $service $service_report true) (state $pass $pass_report false)]
    if ($units | all {|u| $u.state == "done" }) { return }
    let ready = $units | where state == "ready"
    # The units share a lock. A deployment starts both itself and reports
    # their result.
    if ($ready | is-not-empty) and ($units | all {|u| $u.state != "running" }) and not (deploying) {
      for u in $ready {
        print $"Starting ($u.unit) again"
        # A run that waits leaves the main unit active.
        ^systemctl (if $u.active { "restart" } else { "start" }) -- $u.unit | complete | ignore
      }
      $delay = [($delay * 2) 15min] | math min
    }
  }
}

# A unit counts a run that waits as successful, so that the deployment goes
# on. Its repetition starts here.
def "main after" [report: path, recover: string] {
  if (waits $report) { ^systemctl start --no-block -- $recover }
}

# Whether the unit's last run reported that it waits. The exit status of
# its command does not survive a reload of systemd.
def waits [report: path]: nothing -> bool {
  ($report | path exists) and (open --raw $report | lines | any {|line| $line ends-with 'outcome="waiting"} 1' })
}

# "running", "ready" to start again, "waiting" for a unit that it requires,
# or "done".
def state [unit: string, report: path, main: bool]: nothing -> record {
  let current = show [ActiveState ExecMainStatus ExecMainStartTimestampMonotonic InactiveEnterTimestampMonotonic Requires] [$unit] | first
  let required = if $main and $current.ActiveState in ["inactive" "failed"] {
    show [ActiveState InactiveEnterTimestampMonotonic] ($current.Requires | split row --regex '\s+' | where $it ends-with ".service")
  } else { [] }
  let state = if $current.ActiveState in ["activating" "reloading" "deactivating"] {
    "running"
  } else if $main and (prevented $current $required) {
    # Never start a unit that it requires here. It may have been refused for
    # good.
    if ($required | all {|r| $r.ActiveState not-in ["failed" "activating" "deactivating"] }) { "ready" } else { "waiting" }
  } else if (waits $report) {
    # A main unit that somebody stopped since stays stopped.
    if $main and $current.ActiveState == "inactive" { "done" } else { "ready" }
  } else if $current.ActiveState == "failed" and $current.ExecMainStatus == "75" {
    "ready"
  } else {
    "done"
  }
  {unit: $unit, state: $state, active: ($current.ActiveState == "active")}
}

# Whether a unit that it requires kept the main unit from starting: it has not
# started since boot, or the other went down after it, as in a restart, which
# stops the main unit first.
def prevented [current: record, required: list<any>]: nothing -> bool {
  let down = $current.InactiveEnterTimestampMonotonic | into int
  $current.ExecMainStartTimestampMonotonic == "0" or ($required | any {|r|
    $r.ActiveState != "inactive" and ($r.InactiveEnterTimestampMonotonic | into int) > $down
  })
}

def show [properties: list<string>, units: list<string>]: nothing -> list<any> {
  # Without a unit, systemctl shows the manager.
  if ($units | is-empty) { return [] }
  ^systemctl show $"--property=($properties | str join ',')" ...$units | str trim | split row "\n\n"
    | each {|unit| $unit | lines | parse "{key}={value}" | transpose --header-row --as-record }
}

# The switch holds this lock while it runs.
def deploying []: nothing -> bool {
  let lock = "/run/nixos/switch-to-configuration.lock"
  ($lock | path exists) and (^flock --nonblock --shared $lock true | complete).exit_code != 0
}
