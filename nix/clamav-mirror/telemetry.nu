def main [systemctl: path, updater: string] {
  cd $env.STATE_DIRECTORY
  let databases = ls db | where name =~ '^db/\w[\w-]*[.](cvd|cld)$' | each {|file|
    let header = open --raw $file.name | first 512 | decode utf-8 | split row ":"
    let stem = $file.name | path parse | get stem
    [
      $"idr_clamav_mirror_database_version{database=\"($stem)\"} ($header.2 | into int)"
      $"idr_clamav_mirror_database_timestamp_seconds{database=\"($stem)\"} ($header.8 | str trim | into int)"
    ]
  } | flatten
  let last = try { ls freshclam-success | get 0.modified | format date "%s" } catch { "0" }
  let samples = if "SERVICE_RESULT" in $env {
    let unit = ^$systemctl show --property=ExecMainStartTimestampMonotonic,ExecMainExitTimestampMonotonic,CPUUsageNSec $updater
      | lines | parse "{name}={value}" | transpose --header-row --as-record
      | into int ExecMainStartTimestampMonotonic ExecMainExitTimestampMonotonic CPUUsageNSec
    let previous = try {
      open --raw mirror.prom | lines | parse "idr_clamav_mirror_checks_total {n}" | get 0.n | into int
    } catch { 0 }
    [
      $"idr_clamav_mirror_checks_total ($previous + 1)"
      $"idr_clamav_mirror_update_failed (($env.SERVICE_RESULT != 'success') | into int)"
      $"idr_clamav_mirror_duration_seconds (($unit.ExecMainExitTimestampMonotonic - $unit.ExecMainStartTimestampMonotonic) / 1e6)"
      $"idr_clamav_mirror_cpu_seconds ($unit.CPUUsageNSec / 1e9)"
    ]
  } else {
    try { open --raw mirror.prom | lines | where {|line| $line !~ '_database_|_success_timestamp_' } } catch { [] }
  }
  [...$databases $"idr_clamav_mirror_success_timestamp_seconds ($last)" ...$samples ""]
    | str join "\n" | save --force mirror.new
  mv --force mirror.new mirror.prom
}
