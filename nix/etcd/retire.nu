# Probe the private Raft addresses because the controller's list of client
# endpoints may include only the coordinator.
def reachable [url: string, cluster: string] {
  let result = (^curl --silent --show-error --noproxy "*" --max-time 3 --output /dev/null
    --write-out "%{http_code}:%{num_connects}:%header{x-etcd-cluster-id}" $"($url)/members" | complete)
  # A refused connection or connect timeout. A peer that accepts TCP but
  # cannot return its roster is still reachable.
  if $result.exit_code in [7 28] and $result.stdout == "000:0:" { return false }
  if $result.exit_code != 0 or $result.stdout != $"200:1:($cluster)" {
    error make {msg: $"Could not verify the cluster at ($url): ($result.stdout) ($result.stderr)"}
  }
  true
}

def --wrapped admin [...args: string] {
  let password = open --raw ($env.CREDENTIALS_DIRECTORY | path join root-password) | str trim --right
  let result = with-env {ETCDCTL_USER: root, ETCDCTL_PASSWORD: $password} {
    ^etcdctl --hex ...$args | complete
  }
  if $result.exit_code != 0 {
    print --stderr $result.stdout
    error make {msg: $"etcdctl ($args | str join ' ') failed: ($result.stderr | str trim)"}
  }
  $result.stdout | from json
}

def main [parameters: path, --member: string, --force] {
  let cfg = open $parameters
  if $member == $cfg.name {
    error make {msg: "Move the membership coordinator to another voter before retiring it."}
  }
  let url = $cfg.peers | get -o $member
  if $url == null { error make {msg: $"No declared peer named ($member)."} }
  let live = admin member list
  if not ($live.members | any {|m| $m.name? == $cfg.name and $m.peerURLs == [$cfg.url] and not ($m.isLearner? | default false) }) {
    error make {msg: "The membership coordinator must be an existing voter in the configured cluster."}
  }
  # A learner has no name until it has started. Match its declared address.
  let found = $live.members | where {|m| $m.name? == $member or $url in $m.peerURLs }
  if ($found | length) != 1 or $found.0.peerURLs != [$url] or ($found.0.name? | default $member) != $member {
    error make {msg: $"Expected one member at ($url) for ($member). Check the live roster."}
  }
  let target = $found.0.ID
  let cluster = $live.header.cluster_id
  let responder = $live.header.member_id
  if not $force and ($target == $responder or (reachable $url $cluster)) {
    error make {msg: $"($member) is still reachable. Stop it first or use --force."}
  }
  let voters = $live.members | where {|m| $m.ID != $target and not ($m.isLearner? | default false) }
  let available = $voters | where {|m|
    $m.ID == $responder or ($m.peerURLs.0 in ($cfg.peers | values) and (reachable $m.peerURLs.0 $cluster))
  }
  if 2 * ($available | length) <= ($voters | length) {
    error make {msg: $"No confirmed quorum without ($member)."}
  }
  # Bind the operation to the observed ID, even if another operator reuses
  # the name. etcd also checks the reconfiguration when it processes it.
  let now = admin member list
  if $now.header.cluster_id != $cluster or $now.members != $live.members {
    error make {msg: "The etcd membership changed. Check the live roster."}
  }
  let after = admin member remove $target
  print $"Removed ($member) with ID ($target) from cluster ($cluster)."
  for m in $after.members {
    let role = if ($m.isLearner? | default false) { "learner" } else { "voter" }
    print $"  ($m.ID)  ($role)  ($m.name? | default $m.peerURLs.0)"
  }
  for health in (admin endpoint health) {
    print $"($health.endpoint) healthy in ($health.took)"
  }
}
