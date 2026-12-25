# Removes the table that keeps clients from the member's port once the member
# refuses requests without a user. The controller is restarted if the
# member has no authentication although the controller is done, as after the
# member's data was replaced.
def main [table: string, port: int, ...controller: string] {
  mut wait = 0
  loop {
    # Read before asking: each start of the member makes a table with a new
    # handle, so an answer from an earlier start cannot open a later one.
    let closed = ^nft --json list tables inet | from json | get nftables
      | each {|entry| $entry.table? } | compact | where name == $table
    if ($closed | is-empty) { return }
    # The member answers a serializable read from its own state, also without
    # a quorum.
    let reply = ^etcdctl $"--endpoints=http://[::1]:($port)" --dial-timeout=2s --command-timeout=5s get / --consistency=s | complete
    if $reply.exit_code != 0 and $reply.stderr =~ 'etcdserver: user name is empty' {
      let opened = ^nft delete table inet handle $closed.0.handle | complete
      if $opened.exit_code == 0 {
        print "Authentication is enabled. Clients may connect."
        return
      }
    } else if $reply.exit_code == 0 and $wait == 0 {
      $wait = 30
      print "Keeping clients away until authentication is enabled."
      if $controller != [] and (^systemctl is-active ...$controller | complete).exit_code == 0 {
        ^systemctl --no-block try-restart ...$controller
      }
    }
    if $wait > 0 { $wait -= 1 }
    sleep 2sec
  }
}
