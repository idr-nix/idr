# Succeeds once PostgreSQL runs on this member, or while another member
# creates the cluster for it to copy. The mesh's readiness tells separately
# whether the member can serve.
def main [api: string] {
  let started = try {
    let status = http get --max-time 2sec $"($api)/patroni"
    if $status.state == "running" {
      $status.watchdog_failed? != true
    } else if $status.role == "uninitialized" and $status.state == "stopped" {
      # Without a member that creates the cluster, this one may be the only
      # member and have lost its data, which needs the operator.
      (http get --max-time 2sec $"($api)/cluster").members
        | where name != $status.patroni.name
        | any {|member| $member.state in ["initializing new cluster" "running custom bootstrap script" "starting after custom bootstrap"] }
    } else {
      false
    }
  } catch { false }
  if not $started { exit 1 }
}
