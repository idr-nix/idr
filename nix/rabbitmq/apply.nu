def main [definitions: path, reconcile: path, cli: path] {
  let profile = open $cli
  ^rabbitmqctl await_startup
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
