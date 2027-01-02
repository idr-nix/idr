use idr-common.nu [save-atomic lab lab-name sops-policy report-rotated followed following]
use idr-mesh-access.nu [mesh-access-plan sign-mesh-access]
use idr-sops-stage.nu [current decode check-missing checked decrypt stage publish-candidate]

export def rotation-metadata [secrets: record, field: string] {
  let annotation = $secrets | get -o $"($field)@_unencrypted"
  if $annotation == null {
    return null
  }
  $annotation | parse 'interval={interval} modified_ts={modified_ts}' | first
}

def password [length: int] {
  mut text = ""
  while ($text | str length) < $length {
    $text += (openssl rand -base64 $length | complete | checked "Generating a password" | str replace --all --regex '[^a-zA-Z0-9]' "")
  }
  $text | str substring 0..<$length
}

def script [rule: record, dir: path, slot: string, id: string] {
  let file = $dir | path join $slot
  let outputs = if $rule.scriptPublic { {out: $file, publicOut: $"($file).pub"} } else { {out: $file} }
  let hidden = $env | columns | where $it =~ '^(SOPS_|IDR_|SSH_AUTH_SOCK$|SSH_AGENT_PID$|BASH_ENV$|ENV$|SHELLOPTS$|BASHOPTS$|publicOut$)'
  do {
    hide-env -i ...$hidden
    with-env ($outputs | merge {IDR_REQUEST_ID: $id, IDR_SLOT: $slot}) {
      ^bash --noprofile --norc -euo pipefail -c $rule.generate.script | complete
        | checked $"Generator for ($rule.file)#($rule.key) \(($slot)\)" | ignore
    }
  }
  if ($file | path type) != "file" { error make {msg: $"Generator for ($rule.file)#($rule.key) must write $out"} }
  open --raw $file
}

def private-key [rule: record, directory: path, slot: string] {
  let gen = $rule.generate
  if $gen.random? != null {
    openssl rand $"-($gen.random.encoding)" $gen.random.bytes | complete
      | checked "Generating random bytes" | str replace --all "\n" ""
  } else if $gen.password? != null {
    password $gen.password.length
  } else if $gen.ssh? != null {
    let file = $directory | path join $slot
    ssh-keygen -q -t $gen.ssh.type -N "" -C "" -f $file | complete | checked "Generating an SSH key" | ignore
    open --raw $file
  } else if $gen.wireguard? != null {
    let action = if $gen.wireguard.psk { "genpsk" } else { "genkey" }
    wg $action | complete | checked "Generating a WireGuard key" | str trim
  } else if $gen.nixSigningKey? != null {
    let name = $"($gen.nixSigningKey.name)-(random uuid)"
    ^nix key generate-secret --key-name $name | complete | checked "Generating a Nix signing key" | str trim
  } else if $gen.script? != null {
    # Every retry against the same published generation must name the same
    # provider operation, including retries in another checkout.
    let request = [$env.IDR_GEN_PROJECT $rule.file $rule.key $rule.generation $slot] | to json --raw | hash sha256
    script $rule $directory $slot $request
  } else {
    error make {msg: $"Unknown generator for ($rule.file)#($rule.key)"}
  }
}

# Check existing fields before contacting an issuer. A script is responsible
# for binding its public identifier to the private value it returns.
def credential [rule: record, private: any, saved: any] {
  let label = $"($rule.file)#($rule.key)"
  if ($private | describe) != "string" or ($private | is-empty) {
    error make {msg: $"Expected nonempty UTF-8 text for ($label)"}
  }
  let public = if $rule.scriptPublic {
    if ($saved | describe) != "string" or ($saved | str trim | is-empty) or $saved =~ '[[:cntrl:]]' or ($saved | str trim) == ($private | str trim) {
      error make {msg: $"Expected a distinct public identifier on one line for ($label)"}
    }
    $saved
  } else if $rule.pair {
    let result = if $rule.generate.ssh? != null {
      $private | ssh-keygen -y -P "" -f /dev/stdin | complete
    } else if $rule.nixKey {
      $private | ^nix key convert-secret-to-public | complete
    } else {
      $private | wg pubkey | complete
    }
    let derived = $result | checked $"Deriving public key for ($label)" | str trim
    if $saved != null and $saved != $derived {
      error make {msg: $"Public and private keys of ($label) do not match"}
    }
    $derived
  }
  {private: $private, public: $public}
}

def issue [rule: record, directory: path, slot: string] {
  let private = private-key $rule $directory $slot
  let public = if $rule.scriptPublic {
    let file = $directory | path join $"($slot).pub"
    if ($file | path type) != "file" { error make {msg: $"Generator for ($rule.file)#($rule.key) must write $publicOut"} }
    open --raw $file | str replace --regex '\r?\n$' ''
  }
  credential $rule $private $public
}

def overlaps [a: record, b: record] {
  $a.private == $b.private or ($a.public != null and $a.public == $b.public) or $a.public == $b.private or $a.private == $b.public
}

def material [key: string, item: record] {
  if $item.public == null { {$key: $item.private} } else { {$key: $item.private, $"($key)_pub_unencrypted": $item.public} }
}

def trusted [keys: list] {
  let unique = $keys | uniq
  let malformed = $unique | any {|k| ($k | describe) != "string" or $k !~ '^[^:\s]+:[a-zA-Z0-9+/]{43}=$'}
  if $malformed or (($unique | each {|k| $k | split row ":" | first } | uniq | length) != ($unique | length)) {
    error make {msg: "Invalid Nix public key or conflicting signing key names"}
  }
  $unique
}

# Keep the original deadline during overlap, including on machines that
# first receive this generation after it has been published.
def retention [rule: record, metadata: record, stamp: any, now: int, force: bool] {
  let key = $rule.key
  let previous = $"($key)_previous"
  let public = $"($previous)_pub_unencrypted"
  let date = $"($previous)_at_unencrypted"
  let seconds = $rule.retainFor? | default 0
  let retainPrivate = $seconds > 0 and ($rule.retainPrivate? | default true)
  let history = $stamp.history? | default false
  if $history and (($stamp.retainFor? | describe) != "int" or $stamp.retainFor <= 0 or ($stamp.retainPrivate? | describe) != "bool" or ($stamp.public? | describe) != "bool") {
    error make {msg: $"Unknown credential history for ($rule.file)#($key)"}
  }
  let owned = if $history {
    [$date] | append (if $stamp.retainPrivate { [$previous] } else { [] }) | append (if $stamp.public { [$public] } else { [] })
  } else { [] }
  for field in $owned {
    if $field not-in $metadata {
      error make {msg: $"Missing history for ($rule.file)#($key). Restore the encrypted material."}
    }
  }
  let at = if $history { $metadata | get $date } else { 0 }
  if ($at | describe) != "int" or $at < 0 { error make {msg: $"Invalid history date for ($rule.file)#($key)"} }
  let active = $at != 0 and $now < $at + $stamp.retainFor and not $force
  let keep = if $active { $stamp.retainFor } else { $seconds }
  let secret = if $active { $stamp.retainPrivate } else { $retainPrivate }
  if $active and $retainPrivate and not $secret {
    error make {msg: $"Cannot add private history for ($rule.file)#($key) during a public-key overlap"}
  }
  if $keep > 0 {
    for field in [$previous $public $date $"($previous)@_unencrypted"] {
      if $field in $metadata and $field not-in $owned {
        error make {msg: $"($rule.file)#($field) already exists outside this generator"}
      }
    }
  }
  let refresh = not $active and ($history != ($keep > 0) or $at != 0 or ($history and ($stamp.retainPrivate != $secret or $stamp.retainFor != $keep)))
  {previous: $previous, date: $date, public: $public, owned: $owned, active: $active, seconds: $keep, private: $secret, refresh: $refresh}
}

def plans [file: string, rules: list, initialize: bool, force: bool, now: int, single: bool] {
  let original = current $file
  let metadata = if $original == null { {} } else { $original | decode $file }
  let fields = $rules | each {|rule|
    let key = $rule.key
    let pending = $"($key)_next"
    let nixKey = $rule.generate.nixSigningKey? != null
    let scriptPublic = $rule.generate.script? != null and ($rule.public? | default false)
    let pair = $nixKey or $scriptPublic or $rule.generate.ssh? != null or ($rule.generate.wireguard? != null and not $rule.generate.wireguard.psk)
    let previous = $metadata | get -o $"($key)_generation_unencrypted"
    if $previous != null and ($previous.version? != 1 or ($previous.id? | describe) != "string" or ($previous.next? | describe) != "bool") {
      error make {msg: $"Unknown generation metadata for ($file)#($key)"}
    }
    let access = mesh-access-plan $rule $metadata ($previous.meshAccess? | default false)
    let counter = $previous.generation? | default 0
    if ($counter | describe) != "int" or $counter < 0 { error make {msg: $"Invalid generation for ($file)#($key)"} }
    # A password can have rotated before the service reserved login names.
    # First enrollment must keep both the existing name and its password.
    let base = $previous.loginBase?
    if $base != null and (($base | describe) != "int" or $base < 0 or $base > $counter) {
      error make {msg: $"Invalid login generation for ($file)#($key)"}
    }
    let enroll = ($rule.login? | default false) and $base == null
    let trust = $"($key)_trust_unencrypted"
    let savedTrust = $metadata | get -o $trust
    if ($previous.public? | default false) and not $pair or ($previous.nixKey? | default false) != ($nixKey and $savedTrust != null) {
      error make {msg: $"Inconsistent public fields for ($file)#($key)"}
    }
    if $nixKey and $savedTrust != null { trusted $savedTrust | ignore }
    let history = retention $rule $metadata $previous $now ($force and $rule.rotate != null)
    # A reserved suffix is also a plausible name for an unrelated manual
    # field. Only consume it when this credential actually prepared it.
    let prepared = $previous.next? | default false
    if $rule.next and not $prepared and ($pending in $metadata or $"($pending)_pub_unencrypted" in $metadata or $"($pending)@_unencrypted" in $metadata) {
      error make {msg: $"($file)#($pending) already exists outside this generator. Move it before enabling nextOf."}
    }
    let owned = if $prepared { [$key $pending] } else { [$key] }
    for name in $owned {
      if $name not-in $metadata and ($previous != null or $"($name)@_unencrypted" in $metadata or $"($name)_force_unencrypted" in $metadata or ($pair and $"($name)_pub_unencrypted" in $metadata)) {
        error make {msg: $"Missing previously generated ($file)#($name). Restore the encrypted material."}
      }
    }
    if $scriptPublic and ($owned | any {|k| $k in $metadata and $"($k)_pub_unencrypted" not-in $metadata}) {
      error make {msg: $"Missing public identifier for generated script credential ($file)#($key)"}
    }
    let missing = [$key] | append (if $rule.next { [$pending] } else { [] })
      | where {|name| $name not-in $metadata }
    let saved = rotation-metadata $metadata $key
    let interval = $rule.rotate?.interval? | default ($saved.interval? | default ($env.IDR_ROTATION_DEFAULT_INTERVAL? | default "90day"))
    let age = $now - ($saved.modified_ts? | default $now | into int)
    let due = $age * 1sec >= ($interval | into duration) or (followed $"($file)#($key)") != null
    mut rotate = not $initialize and $rule.rotate != null and $key in $metadata and ($force or (not $enroll and $due and ($missing | is-empty)))
    if $rotate and $history.active {
      let message = $"Cannot rotate ($file)#($key) while the preceding generation is still in use"
      if $single { error make {msg: $message} }
      print --stderr $message
      if not ($access.changed? | default false) { return null }
      $rotate = false
    }
    if $rotate and ($rule.blocked? | default [] | is-not-empty) {
      let message = $"Cannot rotate ($file)#($key): ($rule.blocked | str join ', ')"
      if $force or $single { error make {msg: $message} }
      print --stderr $message
      if not ($access.changed? | default false) { return null }
      $rotate = false
    }
    let incomplete = $pair and ($"($key)_pub_unencrypted" not-in $metadata or ($rule.next and $"($pending)_pub_unencrypted" not-in $metadata))
    let refresh = $rotate or $enroll or ($missing | is-not-empty) or $saved == null
    let next = $rule.next or ($prepared and $initialize)
    let incompleteTrust = $nixKey and ($savedTrust == null or ($owned | any {|k| ($metadata | get -o $"($k)_pub_unencrypted") not-in $savedTrust}))
    let change = $refresh or $incomplete or $incompleteTrust or ($prepared and not $next) or $history.refresh or ($access.changed? | default false)
    # SSH host rotation can re-encrypt a SOPS file without issuing a
    # credential. Such a retry must reuse the provider operation.
    let generation = [($previous.id? | default "initial") $force]
    $rule | merge {
      access: $access, pending: $pending, owned: $owned, missing: $missing, change: $change
      pair: $pair, scriptPublic: $scriptPublic, nixKey: $nixKey, trust: $trust, history: $history
      promote: $rotate, interval: $interval, generation: $generation, counter: $counter, next: $next, refresh: $refresh
    }
  }
  if ($fields | is-empty) or ($initialize and not ($fields | any {|f| $f.change})) { return null }

  let missing = $fields | get missing | flatten
  let access = $fields | each {|f| if $f.access != null and $f.access.field not-in $metadata { $f.access.field } }
  check-missing $file $original ($missing ++ $access)
  let data = if $original == null { {} } else { decrypt $file $initialize }
  if $data == null { return null }
  let changes = $fields | each {|f|
    let keys = $f.owned | where {|k| $k in $data }
    let credentials = $keys | each {|k|
      if not ($metadata | get $k | str starts-with "ENC[AES256_GCM,") {
        error make {msg: $"Expected encrypted ($file)#($k)"}
      }
      credential $f ($data | get $k) ($data | get -o $"($k)_pub_unencrypted")
    }
    if ($credentials | length) == 2 and (overlaps $credentials.0 $credentials.1) {
      error make {msg: $"Current and next credentials coincide for ($file)#($f.key)"}
    }
    let retiring = if $f.history.previous in $f.history.owned {
      if not ($metadata | get $f.history.previous | str starts-with "ENC[AES256_GCM,") {
        error make {msg: $"Expected encrypted history for ($file)#($f.key)"}
      }
      credential $f ($data | get $f.history.previous) ($data | get -o $f.history.public)
    } else if $f.history.public in $f.history.owned {
      {private: null, public: ($data | get $f.history.public)}
    }
    if $f.change { $f | merge {credentials: $credentials, retiring: $retiring} }
  }
  if ($changes | is-empty) { return null }
  {file: $file, original: $original, data: $data, fields: $changes}
}

def candidate [plan: record, force: bool, now: int] {
  mut updates = {}
  mut drop = []
  let data = $plan.data
  for f in $plan.fields {
    let key = $f.key
    let pending = $f.pending
    let dir = $plan.directory | path join ($key | hash sha256)
    mkdir $dir
    let old = $f.credentials.0?
    let prepared = $f.credentials.1?
    let promote = $f.promote and $f.next and not $force
    let current = if not $f.promote and $old != null { $old } else if $promote { $prepared } else {
      issue $f $dir "current"
    }
    let next = if $f.next {
      if not $f.promote and $prepared != null { $prepared } else { issue $f $dir "next" }
    }
    if $next != null and (overlaps $current $next) {
      error make {msg: $"Current and next credentials coincide for ($plan.file)#($key)"}
    }
    if $f.promote and ([$old $prepared $f.retiring] | compact | any {|past|
      (not $promote and (overlaps $current $past)) or ($next != null and (overlaps $next $past))
    }) {
      error make {msg: $"Generator reused an old value for ($plan.file)#($key)"}
    }
    if $f.access != null and ($f.access.changed or $f.promote) {
      let access = sign-mesh-access $f.access $dir $current $f.promote
      $updates = $updates | upsert $f.access.field $access
    }
    $updates = $updates | merge (material $key $current)
    if $f.next {
      $updates = $updates | merge (material $pending $next)
    } else if $prepared != null {
      $drop = $drop | append [$pending $"($pending)@_unencrypted"]
      if $f.pair { $drop = $drop | append $"($pending)_pub_unencrypted" }
    }
    if $f.nixKey {
      let past = if $force and $f.promote { [] } else { $data | get -o $f.trust | default [] }
      let keys = [$current.public $next.public?] | compact | append $past
      $updates = $updates | upsert $f.trust (trusted $keys)
    }

    let h = $f.history
    if not $h.active {
      if $h.seconds > 0 {
        let retiring = $f.promote and not $force
        let last = if $retiring { $old } else { $current }
        $updates = $updates | upsert $h.date (if $retiring { $now } else { 0 })
        if $h.private { $updates = $updates | upsert $h.previous $last.private }
        if $f.pair { $updates = $updates | upsert $h.public $last.public }
      }
      let published = $updates | columns
      $drop = $drop | append ($h.owned | where {|k| $k not-in $published })
    }
    if $force and $f.promote { $updates = $updates | upsert $"($key)_force_unencrypted" (random uuid) }
    let stampKey = $"($key)_generation_unencrypted"
    let before = $data | get -o $stampKey
    let id = if $f.promote or ($f.missing | is-not-empty) or $before.next? != $f.next {
      random uuid
    } else { $before.id }
    mut stamp = {
      version: 1, id: $id, next: $f.next, public: $f.pair, nixKey: $f.nixKey
      history: ($h.seconds > 0), retainFor: $h.seconds, retainPrivate: $h.private
    }
    if $f.access != null { $stamp = $stamp | insert meshAccess true }
    if $f.generate.password? != null or $f.generate.random? != null {
      # Consumers with named login slots use the counter to choose the
      # active slot. Updating history alone must never switch logins.
      $stamp = $stamp | insert generation (if $f.promote { $f.counter + 1 } else { $f.counter })
      if ($f.login? | default false) or $before.loginBase? != null {
        $stamp = $stamp | insert loginBase ($before.loginBase? | default $f.counter)
      }
    }
    $updates = $updates | upsert $stampKey $stamp
    if $f.refresh {
      $updates = $updates | upsert $"($key)@_unencrypted" $"interval=($f.interval) modified_ts=($now)"
    }
  }

  publish-candidate $plan $updates $drop
}

export def generate-secrets [node: any, initialize: bool, force: bool, selector: any] {
  umask rwx------ | ignore
  cd $env.PRJ_ROOT
  let only = if (lab) and $selector != null { $selector | lab-name } else { $selector }
  let matching = open --raw $env.IDR_GENERATORS_FILE | from json | where {|r|
    ($node == null or $node in $r.nodes) and ($only == null or $only == $"($r.file)#($r.key)")
  }
  if ($matching | is-empty) and ($only != null or $node != null) {
    # A lab machine can be configured without a secret of its machine.
    if (following) { return }
    error make {msg: $"No matching generated secret(if ($node | default '' | str starts-with 'lab-') { '. For the lab values of a machine, give its own name and --lab.' })"}
  }
  # Someone writes the lab value of a secret whose script is not run for it.
  let selected = $matching | where {|r| not ($r.written? | default false) }
  # The lab root issues a lab certificate here, with no provider.
  let certs = $selected | where {|r| $r.generate.ca? != null or $r.generate.certificate? != null or ((not $initialize or (lab)) and $r.generate.acme? != null)}
  let local = $selected | where {|r|
    $r.generate.ca? == null and $r.generate.certificate? == null and $r.generate.acme? == null and (not $initialize or $r.generate.script? == null)
  }
  let now = date now | format date "%s" | into int
  let files = $local | group-by file | transpose file rules | each {|f| plans $f.file $f.rules $initialize $force $now ($only != null) }
  hide-env -i SOPS_AGE_RECIPIENTS SOPS_KMS_ARN SOPS_GCP_KMS_IDS SOPS_HUAWEICLOUD_KMS_IDS SOPS_AZURE_KEYVAULT_URLS SOPS_VAULT_URIS SOPS_PGP_FP
  if ($files | is-not-empty) {
    let directory = mktemp -d --tmpdir idr-generate.XXXXXXXXXX | str trim
    try {
      let policy = open (sops-policy)
      let staged = $files | enumerate | each {|f|
        let private = $f.item.fields | each {|r|
          [$r.key] | append (if $r.next { [$r.pending] } else { [] }) | append (if $r.history.private { [$r.history.previous] } else { [] })
        } | flatten
        let candidate = stage $f.item.file ($directory | path join ($f.index | into string)) $policy $force $initialize $private --baseline $f.item
        if $candidate != null { $candidate | insert fields $f.item.fields }
      }
      let candidates = $staged | each {|f| candidate $f $force $now }
      for c in $candidates {
        if (current $c.file) != $c.original {
          error make {msg: $"($c.file) changed while generating credentials. No generated files were replaced."}
        }
      }
      for c in $candidates {
        open --raw $c.candidate | save-atomic $c.file
        if $c.original == null { git add -- $c.file }
        print $"Updated ($c.file)"
      }
      for f in $staged {
        for r in ($f.fields | where promote) { report-rotated $"($f.file)#($r.key)" }
      }
    } finally {|error|
      rm -rf $directory
      if $error != null { error make $error }
    }
  }
  if ($certs | is-not-empty) {
    let flags = if $initialize { ["--initialize"] } else if $force { ["--force"] } else { [] }
    let names = $certs | each {|r| $"($r.file)#($r.key)" }
    ^$env.IDR_UPDATE_CERTS ...$flags ...$names
  }
}
