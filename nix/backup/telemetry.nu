# Writes the state that systemd keeps of the backup jobs and their timers as
# metrics. Any unit that it cannot read fails the whole run, which leaves the
# previous file to age instead of reporting a part as everything.

# Epoch seconds, or null for a time that systemd has not recorded, which
# systemctl shows with an empty value.
def seconds [unit: record, property: string] {
  let value = $unit | get $property
  if $value in ["" "n/a" "@0"] {
    null
  } else if $value =~ '^@\d+$' {
    $value | str substring 1.. | into int
  } else {
    error make {msg: $"($unit.Id) has an unexpected ($property): ($value)"}
  }
}

# Null for "[not set]", as without resource accounting.
def number [unit: record, property: string] {
  let value = $unit | get --optional $property | default ""
  if $value =~ '^\d+$' { $value | into int } else { null }
}

# The one record of a unit, from the records grouped by Id.
def unit-named [units: record, name: string, required: list<string>] {
  let found = $units | get --optional $name | default []
  if ($found | length) != 1 {
    error make {msg: $"systemctl showed ($name) ($found | length) times instead of once"}
  }
  let unit = $found | first
  for property in $required {
    if ($unit | get --optional $property | is-empty) {
      error make {msg: $"systemctl did not show ($property) of ($name)"}
    }
  }
  $unit
}

def main [systemctl: path, jobs_file: path, file: path] {
  let jobs = open $jobs_file
  let names = $jobs | each {|job| [$"($job.unit).service" $"($job.unit).timer"] } | flatten
  let properties = [
    Id LoadState ActiveState Result ExecMainStatus
    InactiveExitTimestamp InactiveEnterTimestamp ExecMainStartTimestamp
    LastTriggerUSec NextElapseUSecRealtime CPUUsageNSec MemoryPeak
  ] | str join ","
  let shown = ^$systemctl show --timestamp=unix --no-pager $"--property=($properties)" -- ...$names | complete
  if $shown.exit_code != 0 {
    error make {msg: $"Could not read the backup units: ($shown.stderr | str trim)"}
  }
  let now = date now | format date "%s" | into int
  let units = $shown.stdout
    | str trim
    | split row "\n\n"
    | each {|stanza| $stanza | lines | parse "{name}={value}" | transpose --header-row --as-record }
    | group-by Id

  let samples = $jobs | each {|job|
    let service = unit-named $units $"($job.unit).service" [LoadState ActiveState Result ExecMainStatus]
    let timer = unit-named $units $"($job.unit).timer" [LoadState ActiveState]
    let running = $service.ActiveState not-in ["inactive" "failed"]
    let exit_status = $service.ExecMainStatus | into int
    let started = seconds $service InactiveExitTimestamp
    let ended = seconds $service InactiveEnterTimestamp
    let program_started = seconds $service ExecMainStartTimestamp
    let triggered = seconds $timer LastTriggerUSec
    let next = seconds $timer NextElapseUSecRealtime

    # systemd resets the result when a run starts. A run that was stopped has
    # the result success, but its program did not exit with 0: it says nothing
    # about the backup.
    let success = if $running or $ended == null {
      null
    } else if $service.ActiveState == "failed" or $service.Result != "success" {
      0
    } else if $exit_status == 0 and $program_started != null and $program_started >= $started {
      1
    } else {
      null
    }

    let elapsed = if $started == null {
      null
    } else if $running {
      [($now - $started) 0] | math max
    } else if $ended != null and $ended >= $started {
      $ended - $started
    } else {
      null
    }

    # A timer that elapses during a run, a manual one too, starts nothing: that
    # run ends after the trigger. A persistent timer remembers its trigger from
    # before a reboot, which is older than the timer's own start.
    let armed = seconds $timer InactiveExitTimestamp | default 0
    let last_activity = [$started $ended 0] | compact | math max
    let ignored = $triggered != null and $triggered >= $armed and $triggered > $last_activity
    # While the job runs, the timer keeps the time at which it elapsed. Timers
    # elapse up to their accuracy late, a minute by default.
    let overdue = $next != null and ($now - $next) > 300
    let missed = (
      $service.LoadState != "loaded"
      or $timer.LoadState != "loaded"
      or $timer.ActiveState != "active"
      or ((not $running) and ($ignored or $overdue))
    )

    let cpu = number $service CPUUsageNSec
    [
      {metric: "idr_backup_running", value: ($running | into int)}
      {metric: "idr_backup_schedule_missed", value: ($missed | into int)}
      {metric: "idr_backup_last_trigger_timestamp_seconds", value: $triggered}
      {metric: "idr_backup_next_run_timestamp_seconds", value: $next}
      {metric: "idr_backup_last_run_success", value: $success}
      {metric: "idr_backup_last_run_end_timestamp_seconds", value: $ended}
      {metric: "idr_backup_run_seconds", value: $elapsed}
      {metric: "idr_backup_run_cpu_seconds", value: (if $cpu != null { $cpu / 1e9 })}
      {metric: "idr_backup_run_memory_peak_bytes", value: (number $service MemoryPeak)}
    ] | where value != null | insert job $job.name
  } | flatten

  $samples
    | group-by metric
    | items {|metric, rows|
      [$"# TYPE ($metric) gauge" ...($rows | each {|row| $"($metric){backup_job=($row.job | to json)} ($row.value)" })]
    }
    | flatten
    | append ""
    | str join "\n"
    | save --force $"($file).new"
  mv --force $"($file).new" $file
}
