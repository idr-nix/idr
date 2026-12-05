# Envoy refuses a SPIFFE bundle map that lists no trust domain, and keeps
# what it read before: a validator that started on such a map never reads
# the next one, and one that read a domain keeps trusting it once the map
# lists none. Envoy so restarts when the map gains its first domain or loses
# its last; what verifies by the map serves nothing without one. Markers in
# Envoy's runtime directory carry what Envoy read from its start to the
# reloads that the mesh asks for when a peer's authority changes.

const bundles = "/run/idr-mesh/trust/spiffe.json"

def domains [] {
  try { open $bundles | get trust_domains | columns | length } catch { 0 }
}

def marker [name: string] {
  $env.IDR_ENVOY_RUNTIME | path join $name
}

# Before Envoy starts, in its namespace, where it reads the map.
def "main start" [] {
  rm --force (marker "restart-due")
  if (domains) == 0 {
    touch (marker "started-empty")
  } else {
    rm --force (marker "started-empty")
  }
}

# At a reload, in its namespace.
def "main check" [] {
  if ((marker "started-empty") | path exists) != ((domains) == 0) {
    touch (marker "restart-due")
  }
}

# Then as root. A restart that systemd takes while the reload runs stops
# Envoy at once, without ExecStop's drain: a unit ordered after Envoy
# restarts it once the reload has ended, unless Envoy has stopped meanwhile.
# Waiting for that unit would wait for this reload.
def "main restart" [unit: string] {
  if ((marker "restart-due") | path exists) {
    rm --force (marker "restart-due")
    print $"($unit): the peers' authorities went from none to some, or back, since Envoy started; restarting it"
    ^systemd-run --no-block --collect --quiet $"--property=After=($unit)" systemctl try-restart --no-block $unit
  }
}

def main [] {}
