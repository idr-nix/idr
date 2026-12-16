# Sets aside a certificate of the kubelet whose authority the cluster does not
# use any more, so that kubelet enrolls again with its bootstrap credential.
# The API servers can declare these authorities in the mesh, which this worker
# then follows without a deployment of its own. It decides on local files
# alone. It always exits 0, so that it never fails a deployment: the next
# change of a certificate or of the declaration, start of the kubelet or
# deployment runs it again.

const prefixes = {client: "kubelet-client", serving: "kubelet-server"}

def now-seconds [] { date now | format date "%s" | into int }

# The authorities that the API servers declare, as the mesh delivers them.
def declared [config: record] {
  if $config.declared == null or not ($config.declared | path exists) { return }
  let value = try { open $config.declared | get value } catch { return }
  let content = $value.content?
  if $content.version? != 1 { return }
  for kind in ($prefixes | columns) {
    let read = $content | get $kind | ^timeout 10s openssl crl2pkcs7 -nocrl -certfile /dev/stdin | complete
    if $read.exit_code != 0 or ($content | get $kind) !~ "BEGIN CERTIFICATE" {
      print --stderr $"Ignoring the declared authorities: the ($kind) bundle is malformed"
      return
    }
  }
  # Workers replace their certificates in the second and third fifth of the
  # grace time, each at its own time, once a controller manager signs with the
  # new authorities.
  let fifth = $content.graceSeconds // 5
  let share = (open --raw /etc/machine-id) + $config.unit | hash sha256 | str substring 0..7 | into int --radix 16
  {
    bundles: ($content | select client serving)
    since: $value.since
    delay: (if $fifth > 0 { $fifth + $share mod (2 * $fifth) } else { 0 })
  }
}

# The authorities to go by, with the time from which on this worker does.
# Without the delivered declaration, as during a boot, the last one counts,
# unless a deployment has brought other authorities since.
def expected [config: record, state: record] {
  let deployed = $config.issuers | items {|kind, file| {$kind: (open --raw $file)} } | into record
  let digest = $deployed | to json --raw | hash sha256
  let declared = declared $config
  let kept = if ($config.kept | path exists) { try { open $config.kept } }
  if $declared != null {
    let digest = $declared.bundles | to json --raw | hash sha256
    let seen = if $state.seen?.digest? == $digest { $state.seen } else { {digest: $digest, at: (now-seconds)} }
    {bundles: $declared.bundles, seen: $seen, due: (([$seen.at $declared.since] | math min) + $declared.delay)}
  } else if $kept.version? == 1 and $kept.deployed == $digest {
    {bundles: $kept.bundles, seen: $state.seen?, due: 0}
  } else {
    {bundles: $deployed, seen: $state.seen?, due: 0}
  } | insert deployed $digest
}

def replace [file: string] {
  let contents = $in
  if ($file | path exists) and (open --raw $file) == $contents { return }
  $contents | save --raw --force $"($file).new"
  ^chmod 0644 $"($file).new"
  ^mv -T $"($file).new" $file
}

def later [config: record, seconds: int] {
  let unit = $"($config.unit)-trust"
  ^systemctl stop $"($unit)-later.timer" | complete | ignore
  ^systemd-run --quiet --collect $"--unit=($unit)-later" $"--on-active=($seconds)s" systemctl start --no-block $"($unit).service"
}

def bundle [config: record, kind: string] { $config.state | path join $"($kind).pem" }

def certificates [config: record] {
  let directories = if $config.directories != null { $config.directories } else if ($config.pki | path exists) {
    ls --all $config.pki | where type == dir | get name
  } else { [] }
  $directories | each {|directory|
    $prefixes | select ...$config.kinds | items {|kind, prefix|
      let file = $directory | path join $"($prefix)-current.pem"
      if ($file | path exists) { {kind: $kind, directory: $directory, file: $file} }
    } | compact
  } | flatten
}

# Any certificate of a bundle is a trust anchor, as for the API servers. The
# time is the kubelet's own concern: an expired certificate enrolls anyway.
# The worker's root owns the file and could put a FIFO in its place.
def backed [bundle: string, file: string] {
  (^timeout 10s openssl verify -partial_chain -no_check_time -CAfile $bundle $file | complete).exit_code == 0
}

def unbacked [config: record] {
  certificates $config | where {|it| not (backed (bundle $config $it.kind) $it.file) }
}

def seconds [dates: string, which: string] {
  $dates | lines | where ($it | str starts-with $"($which)=") | first | str replace $"($which)=" "" | into datetime | format date "%s" | into int
}

def write-metrics [config: record, state: record] {
  let measured = certificates $config | each {|it|
    let read = ^timeout 10s openssl x509 -in $it.file -noout -startdate -enddate | complete
    if $read.exit_code == 0 {
      {kind: $it.kind, start: (seconds $read.stdout notBefore), end: (seconds $read.stdout notAfter)}
    }
  } | compact
  let present = $measured | each {|it| $it.kind }
  let gauge = {|name, field|
    $measured | each {|it| $"($name){certificate=\"($it.kind)\"} ($it | get $field)" }
  }
  [
    "# HELP idr_kubelet_trust_checks_total Checks of the kubelet's certificates against the cluster's authorities."
    "# TYPE idr_kubelet_trust_checks_total counter"
    $"idr_kubelet_trust_checks_total ($state.checks)"
    "# HELP idr_kubelet_certificates_set_aside_total Certificates that no authority of the cluster backed, set aside so that kubelet enrolls again."
    "# TYPE idr_kubelet_certificates_set_aside_total counter"
    ...($prefixes | columns | each {|kind| $"idr_kubelet_certificates_set_aside_total{certificate=\"($kind)\"} ($state.setAside | get $kind)" })
    "# HELP idr_kubelet_certificate_start_seconds Since when the kubelet's current certificate is valid, in seconds since the epoch."
    "# TYPE idr_kubelet_certificate_start_seconds gauge"
    ...(do $gauge idr_kubelet_certificate_start_seconds start)
    "# HELP idr_kubelet_certificate_expiry_seconds When the kubelet's current certificate expires, in seconds since the epoch."
    "# TYPE idr_kubelet_certificate_expiry_seconds gauge"
    ...(do $gauge idr_kubelet_certificate_expiry_seconds end)
    "# HELP idr_kubelet_certificate_present Whether kubelet has a readable certificate of this kind, which it requests from the cluster."
    "# TYPE idr_kubelet_certificate_present gauge"
    ...($config.kinds | each {|kind| $"idr_kubelet_certificate_present{certificate=\"($kind)\"} ($kind in $present | into int)" })
    ""
  ] | str join "\n" | save --force $"($config.metrics).new"
  ^chmod 0644 $"($config.metrics).new"
  ^mv -T $"($config.metrics).new" $config.metrics
}

def set-aside [config: record, found: list] {
  let unit = $"($config.unit).service"
  let running = (^systemctl show --property=ActiveState --value $unit | str trim) not-in [inactive failed]
  if $running { ^systemctl stop $unit }
  try {
    for it in $found {
      let prefix = $prefixes | get $it.kind
      let retired = $it.directory | path join retired
      mkdir $retired
      # One generation stays, for an operator who has to look into it.
      for entry in (ls --all $retired | where {|entry| $entry.name | path basename | str starts-with $prefix }) {
        rm $entry.name
      }
      for entry in (ls --all $it.directory | where {|entry| $entry.name | path basename | str starts-with $prefix }) {
        mv $entry.name $retired
      }
      print $"Set aside the ($it.kind) certificate of ($it.directory | path basename): no authority of the cluster backs it. Kubelet enrolls again."
    }
  } catch {|error|
    print --stderr $"Could not set aside a certificate: ($error.msg)"
  }
  # Without blocking: kubelet starts after this unit.
  if $running { ^systemctl start --no-block $unit }
}

def main [settings: path] {
  try {
    let config = open $settings
    let file = $config.state | path join "state.json"
    let initial = {version: 2, checks: 0, last: 0, setAside: {client: 0, serving: 0}, seen: null}
    mut state = if ($file | path exists) { open $file } else { $initial }
    if $state.version? != 2 { $state = $initial }
    $state.checks = $state.checks + 1
    let expected = expected $config $state
    $state.seen = $expected.seen
    let kinds = $prefixes | columns
    let known = $kinds | all {|kind| bundle $config $kind | path exists }
    let same = $known and ($kinds | all {|kind| (open --raw (bundle $config $kind)) == ($expected.bundles | get $kind) })
    let ahead = $expected.due - (now-seconds)
    if $known and not $same and $ahead > 0 {
      print $"Following the authorities that the cluster declares in ($ahead) seconds"
      later $config $ahead
    } else {
      for kind in $kinds { $expected.bundles | get $kind | replace (bundle $config $kind) }
      if ($config.kept | path dirname | path exists) {
        {version: 1, deployed: $expected.deployed, bundles: $expected.bundles} | to json | replace $config.kept
      }
    }
    let found = unbacked $config
    let wait = $state.last + 60 - (now-seconds)
    if ($found | is-not-empty) and $wait > 0 {
      print $"Waiting ($wait) seconds since the previous certificate was set aside"
      later $config $wait
    } else if ($found | is-not-empty) {
      set-aside $config $found
      $state.last = now-seconds
      for it in $found {
        $state.setAside = ($state.setAside | upsert $it.kind (($state.setAside | get $it.kind) + 1))
      }
    }
    $state | to json | save --force $"($file).new"
    ^mv -T $"($file).new" $file
    write-metrics $config $state
  } catch {|error|
    print --stderr $"Kubelet trust check failed: ($error.msg)"
  }
}
