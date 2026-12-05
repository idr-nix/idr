# Stops nix-grpc-daemon as it asks to be: told once, it takes no new work,
# gives back the builds that no client came for and ends once the others are
# built and published. Told twice, it cancels them. This tells it once, waits
# for the budget, and only then tells it again; meanwhile it reports how many
# builds and downloads are left, from the daemon's metrics when it has them.
# Nothing here may fail before the budget is spent: systemd would tell the
# daemon again at once.

# The sum of a gauge's series with the label kind="<kind>", 0 without any.
def held [lines: list<string>, kind: string] {
  $lines
  | where {|line| $line starts-with 'nix_grpc_inflight{' and ($line | str contains $'kind="($kind)"') }
  | each {|line| try { $line | split row " " | last | into float } catch { 0.0 } }
  | reduce --fold 0.0 {|value, sum| $sum + $value }
  | into int
}

def progress [metrics: string] {
  if $metrics == "-" { return {} }
  try {
    let lines = http get --raw --max-time 2sec $metrics | lines
    {builds: (held $lines "BuildDerivation"), downloads: (held $lines "FetchNars")}
  } catch {
    {}
  }
}

def gone [pid: int] {
  not ($"/proc/($pid)" | path exists)
}

def uptime-seconds [] {
  open --raw /proc/uptime | split row " " | first | into float
}

def report [event: string, fields: record] {
  let rest = $fields | items {|key, value| $"($key)=($value)" } | str join " "
  print $"event=($event) ($rest)"
}

def main [budget: int, metrics: string, pid?: int] {
  # The daemon may have ended already, as after a crash.
  if $pid == null or (gone $pid) { return }
  let started = uptime-seconds
  ^kill -TERM $pid
  report "drain_started" {budget_s: $budget}
  mut last_report = 0
  loop {
    let waited = (((uptime-seconds) - $started) | math floor)
    if (gone $pid) {
      report "drain_done" {outcome: "drained", waited_s: $waited}
      return
    }
    if $waited >= $budget { break }
    if $waited >= ($last_report + 30) and ($budget - $waited) > 2 {
      report "drain_progress" ({waited_s: $waited} | merge (progress $metrics))
      $last_report = $waited
    }
    sleep 1sec
  }
  report "drain_timeout" {budget_s: $budget, outcome: "canceling"}
  # Told again, it cancels the builds, whose clients ask the scheduler for
  # another builder, and ends within seconds.
  ^kill -TERM $pid
  for _ in 1..30 {
    if (gone $pid) {
      report "drain_done" {outcome: "canceled"}
      return
    }
    sleep 1sec
  }
  report "drain_done" {outcome: "killed"}
}
