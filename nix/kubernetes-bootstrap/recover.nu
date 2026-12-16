def main [unit: string] {
  # Status 1 is a refusal, which takes a new declaration. A timeout, a lost
  # process or a missing dependency can pass. A deployment resets the status.
  # A new run can be refused while this one waits for the switch.
  mut delayed = false
  loop {
    if (^systemctl show --property=ExecMainStatus --value $"($unit).service" | str trim) == "1" {
      print "Bootstrap was refused. Correct the cause and restart it, or deploy again."
      return
    }
    if $delayed and not (deploying) { break }
    sleep 30sec
    $delayed = true
  }
  # The look for damage after a deployment starts only the main unit. With
  # neither failed, somebody has repeated the run meanwhile.
  let failed = [$"($unit)-apply.service" $"($unit).service"]
    | where {|name| (^systemctl is-failed --quiet $name | complete).exit_code == 0 }
  if ($failed | is-empty) { return }
  print $"Starting ($failed.0) again"
  ^systemctl start --no-block -- $failed.0
}

# The switch holds this lock while it runs.
def deploying []: nothing -> bool {
  let lock = "/run/nixos/switch-to-configuration.lock"
  ($lock | path exists) and (^flock --nonblock --shared $lock true | complete).exit_code != 0
}
