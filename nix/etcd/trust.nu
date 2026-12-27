# What a client of an etcd cluster trusts, as root. A client has the cluster's
# certificate authority from its configuration, while members get theirs in a
# deployment of their own, before or after. So a client also trusts the
# authorities that it had before, until every endpoint is accepted with the
# configured one alone.

# A file of certificates, each on lines of its own.
def pem [path: string] {
  let text = open --raw $path | str trim
  if $text == "" { "" } else { $text + "\n" }
}

def install [state: string, authority: string] {
  let remembered = $state | path join remembered.pem
  let old = if ($remembered | path exists) { pem $remembered } else { "" }
  let fresh = $state | path join trust.pem.new
  (pem $authority) + $old | save --force --raw $fresh
  ^chmod 0644 $fresh
  ^mv -T $fresh ($state | path join trust.pem)
}

# Before the client starts: the configured authority, and those before it.
def "main prepare" [state: string, authority: string] {
  mkdir $state
  # Whatever the unit's mask: the client reads its trust here.
  ^chmod 0755 ($state | path dirname) $state
  let configured = $state | path join configured.pem
  let remembered = $state | path join remembered.pem
  if ($configured | path exists) and (pem $configured) != (pem $authority) {
    let old = if ($remembered | path exists) { pem $remembered } else { "" }
    # Replaced at once: a run cut short loses none of them.
    (pem $configured) + $old | save --force --raw $"($remembered).new"
    ^mv -T $"($remembered).new" $remembered
  }
  pem $authority | save --force --raw $"($configured).new"
  ^mv -T $"($configured).new" $configured
  install $state $authority
  # The client that starts now reads this trust: no restart is owed.
  rm --force ($state | path join restart-owed)
}

# Now and then: forgets the authorities before the configured one once no
# endpoint needs them, and restarts the unit, which read its trust at start.
# With a file for metrics, also says how many it still remembers, and through
# how many replacements of the authority the furthest endpoint is accepted: a
# member serves only so many, so a client close to that needs a deployment.
def "main settle" [state: string, authority: string, unit: string, metrics: string, ...endpoints: string] {
  let remembered = $state | path join remembered.pem
  let trust = $state | path join trust.pem
  # A run for a configuration that a deployment has since replaced forgets
  # nothing: what it would forget may be what the new one remembers. The
  # units take one lock, so the configuration does not change meanwhile.
  let configured = $state | path join configured.pem
  if not ($configured | path exists) or (pem $configured) != (pem $authority) {
    return
  }
  # A run that forgot the authorities before but was cut short: the unit
  # still runs with them. Its start removes the note.
  let owed = $state | path join restart-owed
  if ($owed | path exists) and $unit != "" {
    install $state $authority
    ^systemctl --no-block try-restart $unit
  }
  # Nothing to forget and nothing to say: no endpoint is asked.
  if not ($trust | path exists) or (not ($remembered | path exists) and $metrics == "") {
    return
  }
  let probes = probe $authority $trust $endpoints
  if ($remembered | path exists) and ($probes | all {|probe| $probe.alone }) {
    # Noted first: a run cut short after this still has the unit restarted.
    if $unit != "" { touch $owed }
    rm $remembered
    install $state $authority
    print "Every endpoint is accepted with the configured certificate authority; the previous ones are no longer trusted."
    if $unit != "" {
      # Without waiting: its start takes the lock that this run holds.
      ^systemctl --no-block try-restart $unit
    }
  }
  if $metrics != "" {
    let count = if ($remembered | path exists) { open --raw $remembered | lines | where {|line| $line =~ 'BEGIN CERTIFICATE' } | length } else { 0 }
    report $unit $metrics $count $probes
  }
}

# A configured trust bundle carries all authorized generations. Never
# recover a removed issuer from a machine's previous deployments.
def "main observe" [authority: string, unit: string, metrics: string, ...endpoints: string] {
  report $unit $metrics 0 (probe $authority $authority $endpoints)
}

def probe [authority: string, trust: string, endpoints: list<string>] {
  $endpoints | each {|endpoint|
    let host = $endpoint | str replace --regex ':[0-9]+$' '' | str trim --char '[' | str trim --char ']'
    let named = if $host =~ '^[0-9.]+$' or $host =~ ':' { ["-verify_ip" $host] } else { ["-servername" $host "-verify_hostname" $host] }
    let alone = "" | ^timeout 5 openssl s_client -connect $endpoint ...$named -partial_chain -CAfile $authority -verify_return_error | complete
    # Asked again with all that is trusted only where the configured
    # authority alone does not do.
    let through = if $alone.exit_code == 0 or $authority == $trust { $alone } else {
      "" | ^timeout 5 openssl s_client -connect $endpoint ...$named -partial_chain -CAfile $trust -verify_return_error | complete
    }
    # The trusted certificate is the deepest; between it and the endpoint's
    # are the authority and its signatures by earlier ones.
    let depths = $through.stderr | parse --regex 'depth=(?<depth>[0-9]+)' | get depth | each {|depth| $depth | into int }
    {
      alone: ($alone.exit_code == 0)
      accepted: ($through.exit_code == 0)
      crosses: (if $through.exit_code == 0 and ($depths | is-not-empty) { [(($depths | math max) - 1) 0] | math max } else { 0 })
    }
  }
}

def report [unit: string, metrics: string, count: int, probes: list] {
  let fresh = $"($metrics).new"
  [
    "# HELP idr_etcd_trust_remembered Replaced certificate authorities that the client still trusts."
    "# TYPE idr_etcd_trust_remembered gauge"
    $"idr_etcd_trust_remembered{client=\"($unit)\"} ($count)"
    "# HELP idr_etcd_trust_cross_certificates Replacements of the certificate authority through which the client accepts its furthest endpoint."
    "# TYPE idr_etcd_trust_cross_certificates gauge"
    $"idr_etcd_trust_cross_certificates{client=\"($unit)\"} ($probes | get crosses | append 0 | math max)"
    "# HELP idr_etcd_trust_refused_endpoints Endpoints that the client does not accept with all that it trusts."
    "# TYPE idr_etcd_trust_refused_endpoints gauge"
    $"idr_etcd_trust_refused_endpoints{client=\"($unit)\"} ($probes | where {|probe| not $probe.accepted } | length)"
    ""
  ] | str join "\n" | save --force --raw $fresh
  ^chmod 0644 $fresh
  ^mv -T $fresh $metrics
}

def main [] {
  error make {msg: "Usage: idr-etcd-trust prepare|settle|observe ..."}
}
