def main [definitions: path, reconcile: path, cli: path] {
  let profile = open $cli
  if $profile.peers == null {
    ^rabbitmqctl await_startup
    apply $definitions $reconcile $profile
  } else {
    await-boot
    apply $definitions $reconcile $profile
    ^systemd-notify --ready
  }
}

# The unit counts as started while the broker waits for its peers. A broker
# that does not answer is no such wait and holds up the start.
def await-boot [] {
  mut reported = false
  loop {
    let state = boot-state $env.HOME rabbitmqctl
    if $state == "ready" { return }
    if $state != "unreachable" and not $reported {
      ^systemd-notify --ready
      $reported = true
    }
    sleep 5sec
  }
}

def apply [definitions: path, reconcile: path, profile: record] {
  # Give new quorum queues and streams their replicas when forming a cluster.
  # A member can be unavailable during an ordinary deployment.
  if $profile.peers != null {
    let members = ((open $profile.peers).members | length) + 1
    ^rabbitmqctl await_online_nodes $members --timeout 120 | complete | ignore
  }

  ^rabbitmqctl eval_file $profile.rotate
  for attempt in 1..3 {
    let result = ^rabbitmqctl eval (open --raw $reconcile) $definitions ($profile.managed | to json --raw) | complete
    if $result.exit_code == 0 and ($result.stdout | str trim) == "ok" {
      break
    }
    print --stderr $result.stdout $result.stderr
    if $attempt == 3 {
      error make {msg: "RabbitMQ refused the declared definitions."}
    }
    sleep 5sec
  }

  let cluster = ^rabbitmqctl cluster_status --formatter json | from json
  let versions = $cluster.versions | values | get rabbitmq_version | uniq
  if ($versions | is-empty) or "" in $versions or ($cluster.versions | columns | sort) != ($cluster.running_nodes | sort) {
    error make {msg: "Could not determine the RabbitMQ release on every running member."}
  }
  if ($cluster.running_nodes | sort) != ($cluster.disk_nodes | sort) or ($versions | length) > 1 {
    print --stderr "Deferring feature flags until all members run the same release."
    return
  }
  ^rabbitmqctl enable_feature_flag all
  let flags = ^rabbitmqctl list_feature_flags name state stability --formatter json | from json
  let missing = $flags | where stability == stable and state != enabled | each {|flag| $flag.name}
  if ($missing | is-not-empty) {
    error make {msg: $"RabbitMQ did not enable stable flags: ($missing | str join ', ')"}
  }
}
