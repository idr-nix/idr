# Holds the start of a unit, such as kubelet, until the API servers that it
# uses are within the supported version skew: every one that a mesh name
# resolves to, or the one that another name or an address reaches. A server
# that does not answer may be older, so it holds the start as well. The unit
# starts once the file `passed` exists or, with `perVersion`, holds its version.
# With `selected`, maintenance replaces the unit's program: the file names the
# version that runs until then, which may start while the new one waits. The
# file `passed` then holds the newer of the two that the API servers allow.
# `await` precedes each start of a unit that needs an API server to start.

def minor-of [info: record] {
  let field = {|name| $info | get --optional $name | default "" | str replace --all --regex '[^0-9]' '' }
  let emulated = do $field emulationMinor
  if $emulated != "" {
    {major: (do $field emulationMajor | into int), minor: ($emulated | into int)}
  } else {
    {major: (do $field major | into int), minor: (do $field minor | into int)}
  }
}

# Of a version such as 1.37, for comparisons.
def rank [version: string] {
  let parts = $version | split row "." | each { into int }
  $parts.0 * 1000 + $parts.1
}

# The credentials that the held unit has, in the order in which it uses them.
def credentials [cfg: record] {
  let current = if ($cfg.pki? == null) { [] } else {
    glob ($cfg.pki | path join "*" "kubelet-client-current.pem") | each {|pair| {cert: $pair, key: $pair} }
  }
  let client = if $cfg.client == null { [] } else { [$cfg.client] }
  let token = if $cfg.token == null or not ($cfg.token | path exists) { [] } else { [{token: $cfg.token}] }
  $current ++ $client ++ $token
}

# The answer to the first credential that the API server accepts, if any.
def request [cfg: record, address: string, endpoint: string] {
  let url = $"https://($cfg.server):($cfg.port)($cfg.path? | default '')/($endpoint)"
  let target = if ($address | str contains ":") { $"[($address)]" } else { $address }
  # The URL keeps the name that TLS verifies.
  let route = if $target == $cfg.server { [] } else { [--connect-to $"($cfg.server):($cfg.port):($target):($cfg.port)"] }
  let common = [--silent --show-error --fail --max-time 5 --cacert $cfg.caFile ...$route]
  for credential in (credentials $cfg) {
    let answer = if ($credential.token? != null) {
      $"Authorization: Bearer (open --raw $credential.token | str trim)" | ^curl ...$common --header @- $url | complete
    } else {
      ^curl ...$common --cert $credential.cert --key $credential.key $url | complete
    }
    if $answer.exit_code == 0 { return $answer.stdout }
  }
  null
}

def ask [cfg: record, address: string] {
  let answer = request $cfg $address version
  if $answer != null { minor-of ($answer | from json) }
}

# The API servers that the held unit may reach. Unlike the peers file, mesh
# DNS leaves out an instance whose registration expired, as on a machine that
# lost power, while another one is registered. curl tries the addresses of
# another name in turn, as the held unit's client does.
def servers [name: string] {
  if not ($name | str ends-with ".mesh") { return [$name] }
  let answer = ^getent ahostsv6 $name | complete
  if $answer.exit_code != 0 { return [] }
  $answer.stdout | lines | each {|line| $line | split row --regex '\s+' | first } | uniq
}

# One answer of every API server, without a version if it gave none.
def observe [cfg: record] {
  servers $cfg.host | each {|address| {address: $address, version: (ask $cfg $address)} }
}

# Why the API servers do not allow this version of the unit, if they do not.
def verdict [cfg: record, observed: list, wanted: string] {
  let name = $cfg.held.name
  if ($observed | is-empty) {
    return {reason: "none-ready", server: "", message: $"($cfg.host) resolves to no API server"}
  }
  let skew = if $name == "kubelet" { 3 } else { 1 }
  # An older server decides also while another one does not answer.
  for server in ($observed | sort-by {|s| $s.version == null }) {
    if $server.version == null {
      return {reason: "no-answer", server: $server.address, message: $"API server ($server.address) does not answer"}
    }
    let actual = $"($server.version.major).($server.version.minor)"
    if (rank $actual) < (rank $wanted) {
      return {reason: older, server: $server.address, actual: $actual, message: $"API server ($server.address) runs ($actual), older than ($name) ($wanted)"}
    }
    if (rank $actual) > (rank $wanted) + $skew {
      return {reason: too-new, server: $server.address, actual: $actual, message: $"API server ($server.address) runs ($actual), too new for ($name) ($wanted)"}
    }
  }
  null
}

def publish [path: path, lines: list<string>] {
  let draft = $"($path).tmp"
  $lines | str join "\n" | $in + "\n" | save --force --raw $draft
  mv --force $draft $path
}

# The held unit's start condition with `perVersion`. A held start leaves the
# file `holds`, so that the wait starts the unit once its version passes:
# systemd keeps no reliable record of a skipped start, as reset-failed clears
# its result.
def "main condition" [file: path] {
  let cfg = open $file
  let version = $"($cfg.held.major).($cfg.held.minor)"
  let passed = allowed $cfg
  if $passed == $version { return }
  if $passed != null and $cfg.emulateFrom? != null {
    let lowest = $"($cfg.held.major).($cfg.emulateFrom)"
    if (rank $passed) >= (rank $lowest) and (rank $passed) <= (rank $version) { return }
  }
  mkdir ($cfg.holds | path dirname)
  touch $cfg.holds
  exit 1
}

# A server that has lost etcd or not yet read its access rules may still
# tell its version. Give it a minute before the client's authentication lookup.
def "main await" [file: path] {
  let cfg = open $file
  let deadline = (date now) + 1min
  while (date now) < $deadline {
    if (try { servers $cfg.host | any {|address| (date now) < $deadline and (request $cfg $address readyz) != null } } catch { false }) { return }
    sleep 1sec
  }
}

def allowed [cfg: record] {
  if ($cfg.passed | path exists) { open --raw $cfg.passed | str trim }
}

# The version that maintenance has selected, if it selects this unit's program.
def selection [cfg: record] {
  if $cfg.selected? != null and ($cfg.selected | path exists) { open $cfg.selected | get kubernetes }
}

# Starts the held unit, if the version check held a start: since an earlier
# version passed, the unit may have been stopped on purpose.
def release [cfg: record, --refresh] {
  let service = $"($cfg.held.unit).service"
  # A start job in progress may have looked for the file before it existed.
  while (^systemctl show --property=Job --value $service | str trim) != "" { sleep 1sec }
  if not ($cfg.holds | path exists) {
    if $refresh { ^systemctl try-restart --no-block $service }
    return
  }
  rm $cfg.holds
  loop {
    let start = ^systemctl start --no-block $service | complete
    if $start.exit_code == 0 { return }
    print --stderr --no-newline $start.stderr
    sleep 5sec
  }
}

# The manager and scheduler can follow the oldest serving API during a
# multi-step upgrade. A missing answer still prevents choosing a version.
def acting [cfg: record, observed: record, target: string] {
  if $cfg.emulateFrom? == null or $observed.error? != null { return $target }
  let servers = $observed.servers
  if ($servers | is-empty) or ($servers | any {|s| $s.version == null or $s.version.major != $cfg.held.major }) { return $target }
  let low = $servers | get version.minor | math min
  let minor = [$low $cfg.held.minor] | math min
  if $minor < $cfg.emulateFrom { return $target }
  $"($cfg.held.major).($minor)"
}

def main [file: path] {
  let cfg = open $file
  let held = $cfg.held
  let metric = $cfg.metric
  let version = $"($held.major).($held.minor)"
  mut last = ""
  loop {
    let passed = allowed $cfg
    let selected = selection $cfg
    # The older program runs on until maintenance selects the unit's own one.
    let older = if $selected != null and (rank $selected) < (rank $version) { $selected }
    # A newer version that passed stays, for a rollback to its program.
    let done = $passed != null and (if $cfg.selected? != null { (rank $passed) >= (rank $version) } else { $passed == $version or not ($cfg.perVersion? | default false) })
    if $done and $older == null {
      # A wait for another version, given up as by a rollback, ends here.
      if ($cfg.started | path exists) {
        publish $cfg.metrics []
        rm $cfg.started
      }
      # Its version passed, so no start of it is held.
      rm --force $cfg.holds
      return
    }
    # The first start of this wait, which a restart with new settings keeps.
    if not $done and not ($cfg.started | path exists) { date now | format date "%s" | save --raw $cfg.started }
    let observed = try { {servers: (observe $cfg)} } catch {|e| {error: $e.msg} }
    let wanted = acting $cfg $observed $version
    let hold = if $observed.error? != null { {reason: error, server: "", message: $observed.error} } else {
      verdict $cfg $observed.servers $wanted
    }
    if $hold == null {
      if not $done and $wanted != $passed {
        let waited = ((date now) - (open --raw $cfg.started | into datetime --format "%s")) / 1sec | math floor
        publish $cfg.metrics [
          $"# HELP ($metric)_wait_seconds How long ($held.name) waited for the API servers to run its version."
          $"# TYPE ($metric)_wait_seconds gauge"
          $"($metric)_wait_seconds ($waited)"
        ]
        publish $cfg.passed [$wanted]
        rm --force $cfg.started
        print --stderr $"The API servers allow ($held.name) ($wanted) after ($waited) s"
        if $cfg.emulateFrom? != null and $passed != null {
          release $cfg --refresh
        } else { release $cfg }
        # A restart of this unit later leaves the held unit alone.
        if $older == null and $wanted == $version { return }
      }
      $last = ""
    } else if $done and $hold.reason == older {
      # An older API server returned before maintenance took the new version.
      publish $cfg.passed [$older]
      continue
    } else if not $done {
      if $passed == null and $older != null and $observed.error? == null and (verdict $cfg $observed.servers $older) == null {
        publish $cfg.passed [$older]
        release $cfg
        continue
      }
      let waited = ((date now) - (open --raw $cfg.started | into datetime --format "%s")) / 1sec | math floor
      # A held start means that the older program cannot run here.
      let running = if $passed == null or ($cfg.holds | path exists) { "" } else { $older | default "" }
      publish $cfg.metrics [
        $"# HELP ($metric)_waiting_seconds How long ($held.name) has waited for the API servers to run its version, for what, and which older version runs on meanwhile."
        $"# TYPE ($metric)_waiting_seconds gauge"
        $"($metric)_waiting_seconds{reason=\"($hold.reason)\",server=\"($hold.server)\",server_version=\"($hold.actual? | default '')\",client_version=\"($version)\",running_version=\"($running)\"} ($waited)"
      ]
      let impact = if $held.name != "kubelet" { "" } else if $running == "" { ". This worker runs no Pods while it waits" } else { $". Kubelet ($running) runs on while it waits" }
      if $"($hold.message)($impact)" != $last {
        $last = $"($hold.message)($impact)"
        print --stderr $"Holding ($held.name): ($last)"
      }
    }
    # Nothing is down while the older version runs on.
    sleep (if $older != null and (allowed $cfg) != null { 30sec } else { 5sec })
  }
}
