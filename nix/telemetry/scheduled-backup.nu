# Records the events of a backup that a systemd timer starts, and writes the
# gauges that the alerts of scheduled-backup.nix read. A module puts this file
# before its own Nushell program.
#
# `directory` keeps backup-status.json and backup.prom. `cluster` is the same on
# every member, or `standalone`. The events of a run, in their order:
# - due: the timer has started the unit, which has not waited for anything yet.
# - standby: another member holds the lease.
# - start: this member begins the backup.
# - success: the backup is complete and in its place.
# - stop: the unit has stopped, whatever it did.
#
# The status has times in seconds since the epoch, or 0 for none:
# - previous, triggered: the timer's last two starts.
# - due: some member must have completed a run triggered after this time.
# - started: when the running backup began.
# - completed, failed: when the last run that ended so was triggered. The run
#   can begin much later, even after the next scheduled time.
#
# A failure to record never fails the backup.
def scheduled-backup [directory: path, prefix: string, cluster: string, event: string] {
  try {
    let now = date now | format date "%s" | into int
    let file = $directory | path join backup-status.json
    let none = {version: 1, previous: 0, triggered: 0, due: 0, started: 0, completed: 0, failed: 0, duration: 0}
    let saved = try { open --raw $file | from json } catch { $none }
    let known = if $saved.version? == 1 { $saved } else { $none }
    # A backup that still counts as running did not complete, as after a crash
    # of the machine.
    let status = if $event in ["due" "stop"] and $known.started > 0 {
      $known | merge {failed: $known.triggered, started: 0}
    } else { $known }

    let previous = if $status.triggered < $now { $status.triggered } else { 0 }
    # Each member expects a backup since its previous trigger, not since this
    # one: one that catches up late finds the backup that another member has
    # made. The ten minutes pass over the run of the previous trigger, which
    # was a little later where clocks differ or the timer was less punctual.
    let due = if $previous > 0 { $previous + ([600 (($now - $previous) // 2)] | math min) } else { $now - 600 }
    # On standby without a previous trigger, this member cannot tell whether the
    # holder has already made the backup.
    let status = match $event {
      "due" => ($status | merge {previous: $previous, triggered: $now, due: $due})
      "standby" => (if $status.previous == 0 { $status | merge {due: 0} } else { $status })
      "start" => ($status | merge {started: $now})
      "success" => ($status | merge {started: 0, completed: $status.triggered, duration: ($now - $status.started)})
      "stop" => $status
    }
    $status | to json | save --force $"($file).new"
    mv --force $"($file).new" $file

    let labels = if $cluster == "standalone" { "" } else { $'{idr_($prefix)_cluster="($cluster)"}' }
    let output = $directory | path join backup.prom
    ["due" "triggered" "started" "completed" "failed"]
      | each {|time| {name: $"($time)_timestamp_seconds", value: ($status | get $time)} }
      | append {name: "duration_seconds", value: $status.duration}
      | each {|gauge|
        let metric = $"idr_($prefix)_backup_($gauge.name)"
        $"# TYPE ($metric) gauge\n($metric)($labels) ($gauge.value)\n"
      }
      | str join
      | save --force $"($output).new"
    mv --force $"($output).new" $output
  } catch {|error| print --stderr $"Recording the backup's state failed: ($error.msg)" }
}
