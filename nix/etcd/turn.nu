# A deployment restarts all members of a cluster at about the same time, which
# costs it its quorum. Here they restart by turns. Nothing depends on a turn:
# every wait for one ends, and the member then goes on without it.
#
# A member asks all machines, so that any two members ask one in common, also
# while others do not answer: a deployment that introduces turns can reach them
# later. etcd itself would want a quorum for that, and a password that only the
# RBAC controller has.

# Seconds after which a turn ends if its member does not return. A restart takes
# about five, and longer with a large database, which etcd reads first.
const lease = 30

# The most seconds that a member waits: for two others that do not return.
const longest = 60

# The most seconds that it waits without an answer, or without a leader.
# Without one for longer than an election, there is no quorum left to keep.
const patience = 10

def uptime [] { open --raw /proc/uptime | split row " " | first | into float }

# etcd's metrics listener answers as soon as it has loaded its log.
def member-state [url: string] {
  let metrics = try { http get --raw --max-time 3sec $"($url)/metrics" | lines } catch { return null }
  {leader: ("etcd_server_has_leader 1" in $metrics), learner: ("etcd_server_is_learner 1" in $metrics)}
}

# Nushell's client takes no IPv6 address in a URL.
def peer-get [url: string] {
  let result = ^curl --globoff --noproxy "*" --fail --silent --max-time 3 $url | complete
  if $result.exit_code != 0 { error make {msg: $"($url) does not answer"} }
  $result.stdout
}

# etcd's metric of connected peers does not tell: a member that joined counts
# each of them twice until its next start.
def dispensable [cfg: record] {
  let voters = try { peer-get $"($cfg.members)/members" | from json | where isLearner? != true } catch { return false }
  let running = $voters | where name != $cfg.name | par-each {|voter|
    try { peer-get $"($voter.peerURLs.0)/version"; true } catch { false }
  } | where {|answers| $answers } | length
  let count = $voters | length
  # Of two voters, neither can keep the quorum.
  $running >= ([($count // 2 + 1) ($count - 1)] | math min)
}

def unit-state [unit: string] {
  let shown = ^timeout 5 systemctl show --property=ActiveState,InvocationID $unit | parse --regex '(?<key>\w+)=(?<value>.*)' | transpose --header-row --as-record
  let job = ^timeout 5 systemctl list-jobs --no-legend --plain --full | lines | parse --regex '\d+\s+(?<unit>\S+)\s+(?<type>\S+)' | where unit == $unit | get type.0?
  {active: ($shown.ActiveState == "active"), invocation: $shown.InvocationID, job: $job}
}

def "main decide" [directory: path, member: string, request: string] {
  let request = $request | from json
  let path = $directory | path join turn.json
  let saved = try { open $path } catch { null }
  let turn = if $saved.version? == 1 and $saved.until > (uptime) { $saved }
  if $request.action == "finish" {
    # A late request of the invocation that is about to stop keeps the turn.
    if $turn.member? == $member and $turn.invocation != $request.invocation { rm $path }
    print "{}"
  } else if $turn != null and $turn.member != $member {
    print ({holder: $turn.member, left: ($turn.until - (uptime))} | to json --raw)
  } else {
    {version: 1, member: $member, invocation: $request.invocation, until: ((uptime) + $lease)} | to json | save --force $"($path).new"
    mv --force $"($path).new" $path
    print ({granted: true} | to json --raw)
  }
}

def decide [directory: path, member: string, request: record] {
  ^flock $"($directory)/lock" $env.CURRENT_FILE decide $directory $member ($request | to json --raw)
}

# The socket supplies the address. WireGuard allows each peer to send from its
# own only.
def "main serve" [directory: path, peers: path] {
  let canonical = {|address| $"http://[($address)]" | url parse | get host }
  let remote = do $canonical $env.REMOTE_ADDR
  let member = open $peers | transpose name address | where {|peer| (do $canonical $peer.address) == $remote } | get name.0
  decide $directory $member (^timeout 5 head --bytes=256 | from json)
}

# Null means that there is no answer.
def ask [cfg: record, machine: record, request: record] {
  let reply = if $machine.address == null {
    decide $cfg.directory $cfg.name $request | complete
  } else {
    $request | to json --raw | ^nc -6 -N -w 5 $machine.address $cfg.port | complete
  }
  if $reply.exit_code == 0 and ($reply.stdout | is-not-empty) { $reply.stdout | from json }
}

# Runs before the member stops. Only a queued restart waits, and only until a
# stop or a shutdown replaces it. After a crash, there is nothing left to stop.
def "main take" [parameters: path] {
  let cfg = open $parameters
  let start = uptime
  mut led = $start
  mut answered = {}
  mut silent = []
  mut waited_for = []
  loop {
    let unit = unit-state $cfg.unit
    let member = member-state $cfg.metrics
    # The quorum does not count on a learner.
    if not $unit.active or $unit.job != "restart" or $member.learner? == true { return }
    # All members ask in the same order, so that no two wait for each other.
    mut blocked = ""
    if $member != null {
      let given_up = $silent
      for machine in ($cfg.machines | where name not-in $given_up) {
        let reply = ask $cfg $machine {action: "take", invocation: $unit.invocation}
        if $reply != null { $answered = $answered | upsert $machine.name (uptime) }
        if $reply.granted? == true { continue }
        if $reply != null {
          $blocked = $"($reply.holder) still has it"
          $waited_for = $waited_for | append $reply.holder | uniq
          break
        }
        if (uptime) - ($answered | get --optional $machine.name | default $start) <= $patience {
          $blocked = $"the machine of ($machine.name) does not answer"
          break
        }
        $silent = $silent | append $machine.name
      }
      if $blocked == "" and not (dispensable $cfg) { $blocked = "too few other members run to keep the quorum" }
    }
    let now = uptime
    let waited = $"($now - $start | math round) s"
    if $member != null and $blocked == "" {
      if ($silent | is-not-empty) { print $"No turn from the machines of ($silent | str join ', '), which do not answer." }
      if ($waited_for | is-not-empty) { print $"Waited ($waited) for the turn of ($waited_for | str join ', ')." }
      return
    }
    if $member.leader? == true { $led = $now }
    # A member that still waits for its admission does not answer, and has no
    # vote to keep. Nor does one whose metrics listener the deployment moves:
    # these are the settings of its next start.
    let reason = if $member == null {
      $"etcd does not answer on ($cfg.metrics)"
    } else if $now - $led > $patience {
      "the cluster has no leader"
    } else if $now - $start > $longest {
      $blocked
    }
    if $reason != null {
      print $"Restarting without a turn after ($waited): ($reason)."
      return
    }
    sleep 1sec
  }
}

# Runs after each start. A linearizable read answers once the member has caught
# up with the cluster.
def "main finish" [parameters: path] {
  let cfg = open $parameters
  let end = (uptime) + $lease
  mut left = $cfg.machines
  while (uptime) < $end and ($left | is-not-empty) {
    let current = (member-state $cfg.metrics).leader? == true and (try { http get --raw --max-time 5sec $"($cfg.metrics)/readyz/linearizable_read"; true } catch { false })
    if $current {
      let request = {action: "finish", invocation: (unit-state $cfg.unit).invocation}
      $left = $left | where {|machine| (ask $cfg $machine $request) == null }
    }
    sleep 500ms
  }
}

def main [] {}
