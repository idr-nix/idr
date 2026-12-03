def list-flows [selector: list<string>] {
  let result = (^conntrack -L ...$selector | complete)
  if $result.exit_code != 0 { error make {msg: $result.stderr} }
  $result.stdout | lines
}

def delete-flows [selector: list<string>] {
  let result = (^conntrack -D ...$selector | complete)
  # A flow may expire between listing and deletion.
  if $result.exit_code != 0 and not ($result.exit_code == 1 and ($result.stderr | str contains "0 flow entries")) {
    error make {msg: $result.stderr}
  }
}

def owns-port [entries: list, port: int] {
  $entries | any {|entry|
    if ($entry | describe) == "int" { $port == $entry } else { $port >= $entry.from and $port <= $entry.to }
  }
}

# A conntrack row contains the original tuple followed by the reply tuple.
# Visit the active ports even when the configured relay range is large.
def active-ports [selector: list<string>, tuple: int] {
  list-flows $selector | where $it =~ '\bdport=' | each {|row|
    $row | parse --regex '\bdport=(?<port>\d+)' | get port | get $tuple | into int
  } | uniq
}

def retire-udp [state: record] {
  # The veth may still carry TCP replies. Retire its outgoing UDP bindings so
  # that a steady sender cannot retain the address of its old uplink.
  for item in [[family addr]; [ipv4 $state.workloadAddress4] [ipv6 $state.workloadAddress6]] {
    delete-flows [-f $item.family -p udp --orig-src $item.addr --src-nat]
  }
}

def prune-udp [old: record, new: record] {
  let old_ports = ($old | values | flatten)
  let new_ports = ($new | values | flatten)
  let addresses = ($old | columns | append ($new | columns) | uniq | where $it != "native")
  for address in $addresses {
    let previous = ($old | get --optional $address | default [])
    let retained = ($new | get --optional $address | default [])
    let family = if ($address | str contains ":") { "ipv6" } else { "ipv4" }
    let dnat = [-p udp -f $family --reply-src $address --dst-nat]
    if ($previous | is-not-empty) and $previous != $retained {
      if ($retained | is-empty) {
        delete-flows $dnat
      } else {
        for port in (active-ports $dnat 0) {
          if (owns-port $previous $port) and not (owns-port $retained $port) {
            delete-flows ($dnat | append [--orig-port-dst ($port | into string)])
          }
        }
      }
    }
    # For outbound traffic the public port is in the reply tuple. Only a
    # reservation newly belonging to a different receiver conflicts.
    let snat = [-p udp -f $family --orig-src $address --src-nat]
    if ($new_ports | is-not-empty) and ($old_ports != $new_ports or $previous != $retained) {
      for port in (active-ports $snat 1) {
        if (owns-port $new_ports $port) and not (owns-port $retained $port) and (
          not (owns-port $old_ports $port) or (owns-port $previous $port)
        ) {
          delete-flows ($snat | append [--reply-port-dst ($port | into string)])
        }
      }
    }
  }
}
