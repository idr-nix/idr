use idr-common.nu [save-atomic sops-policy lab lab-name report-rotated followed following]
use idr-sops-stage.nu [current check-missing decrypt stage publish-candidate checked decode]

# The lab flavour's updater has the root that every lab machine trusts. It
# issues a lab machine's certificates in place of an ACME directory.
def lab-root [] {
  if "IDR_LAB_ROOT_KEY" in $env {
    {certificate: $env.IDR_LAB_ROOT_CERTIFICATE, key: $env.IDR_LAB_ROOT_KEY}
  }
}

# The directory that issues a certificate: its own, or Lego's.
def acme-server [cert: record] {
  if (lab-root) != null { return "idr-lab-root" }
  $cert.acmeServer? | default ($env.LEGO_SERVER? | default "https://acme-v02.api.letsencrypt.org/directory")
}

# SOPS round-trips YAML timestamps in UTC with no trailing fractional zeros.
def timestamp [] {
  $in | into datetime | date to-timezone UTC | format date "%Y-%m-%dT%H:%M:%SZ"
}

# The public half is safe to compare. Never emit an input key on error.
def check-pair [name: string, cert: string, key: string, --replacing: string] {
  let actual = $key | ^openssl pkey -passin pass: -pubout | complete
  let expected = $cert | ^openssl x509 -noout -pubkey | complete
  if $actual.exit_code != 0 or $expected.exit_code != 0 or $actual.stdout != $expected.stdout {
    error make {msg: $"Certificate ($name) and its private key do not match"}
  }
  if $replacing != null {
    let old = $replacing | ^openssl pkey -passin pass: -pubout | complete | checked $"Reading the existing key of ($name)"
    if $old == $actual.stdout { error make {msg: $"Issuer reused a key due for rotation for ($name)"} }
  }
}

# The renewal date belongs to the certificate. The rotation date belongs
# to the key and survives a renewal that keeps that key.
def cert-state [cert_name: string, cert: record, saved: record, force: bool] {
  let file = $cert.sopsFile
  if $"($cert_name)_ca_key" in $saved or $"($cert_name)_pki_unencrypted" in $saved {
    error make {msg: $"Certificate ($cert_name) in ($file) has a different issuer type"}
  }
  let leaf = $"($cert_name)_cert_key" in $saved
  let issued = $saved | get -o $"($cert_name)_issue_date_unencrypted"
  if ($leaf != ($"($cert_name)_cert" in $saved)
      or $leaf != ($"($cert_name)_cert_pem" in $saved)
      or $leaf != ($issued != null)) {
    error make {msg: $"Incomplete certificate ($cert_name) in ($file). Restore its missing fields."}
  }
  if not $leaf { return "issue" }

  let domains = $saved | get -o $"($cert_name)_domains_unencrypted"
  let declared = $cert.domains | sort
  let age = $cert.renewAfter * 1day
  let key_date = $saved | get -o $"($cert_name)_key_date_unencrypted" | default $issued | into datetime
  let rotation = $cert.rotate.interval? | default $age | into duration
  let follow = followed $"($file)#($cert_name)"
  let due = $cert.rotate != null and ($force or $key_date + $rotation <= (date now) or $follow == "rotate")
  if $due { return "issue" }
  # Older entries came from the environment's directory.
  let issuer = $saved | get -o $"($cert_name)_acme_server_unencrypted" | default (acme-server {})
  if ($issued | into datetime) + $age <= (date now) or $issuer != (acme-server $cert) or $follow != null { return "renew" }
  if $domains != null {
    return (if ($domains | sort) == $declared { "current" } else { "renew" })
  }
  if (cert-domains $cert_name $file | sort) == $declared { "domains" } else { "renew" }
}

# The DNS names of a saved certificate.
def cert-domains [cert_name: string, sops_file: string] {
  ^sops decrypt --extract ([$"($cert_name)_cert"] | to json --raw) $sops_file
  | openssl x509 -noout -ext subjectAltName
  | lines | skip 1 | str join ","
  | split row "," | str trim
  | where {|name| $name starts-with "DNS:"}
  | str replace "DNS:" ""
}

# Lego keys accounts by host. Separate directories, including two provisioners
# on the same host.
def lego-path [server: string] {
  if $server == "https://acme-v02.api.letsencrypt.org/directory" { return $env.LEGO_PATH }
  $env.LEGO_PATH | path join "issuers" ($server | hash sha256)
}

def account-exists [server: string, email: string] {
  # Lego keeps an account under its server's host and port, with "_" for ":".
  # A server given by Lego's short name is not matched: its accounts start serially.
  let authority = $server | parse --regex '^[a-zA-Z][a-zA-Z0-9+.-]*://(?<authority>[^/?#]+)' | get -o authority.0
  if $authority == null {
    return false
  }
  let account_dir = [(lego-path $server) "accounts" ($authority | str replace --all --regex '[:\\]' "_") $email] | path join

  # A first run that failed leaves the account's key without a registration.
  let registered = (try { open ($account_dir | path join "account.json") | get registration.status } | default "") != ""
  let key_file_exists = [$account_dir $"($email).key"] | path join | path exists
  $registered and $key_file_exists
}

def is-ip [name: string] {
  $name =~ '^[0-9]+(\.[0-9]+){3}$' or ":" in $name
}

def validate-chain [base: string, names: list<string>] {
  let cert = $"($base).crt"
  let issuer = $"($base).issuer.crt"
  # The authenticated ACME directory can serve a private issuer outside
  # our system roots. Validate the issued leaf against the returned chain.
  let trust = if ($issuer | path exists) and ((open --raw $issuer) | is-not-empty) {
    ["-partial_chain" "-trusted" $issuer]
  } else { [] }
  ^openssl verify ...$trust -purpose sslserver $cert | complete | checked "Checking ACME certificate chain and validity" | ignore
  let sans = ^openssl x509 -in $cert -noout -ext subjectAltName | lines | skip 1 | str join "," | split row "," | str trim
  let hosts = $sans | where $it starts-with "DNS:" | str replace "DNS:" "" | str lowercase | sort
  let ips = $names | where {|n| is-ip $n }
  let dns = $names | where {|n| $n not-in $ips}
  let expected = if ($dns | is-empty) { [] } else {
    $dns | str join "\n" | ^idn2 --quiet | lines | str lowercase | sort
  }
  if $hosts != $expected or ($sans | where $it starts-with "IP Address:" | length) != ($ips | length) {
    error make {msg: $"ACME returned different certificate names for ($names)"}
  }
  for ip in $ips {
    ^openssl verify ...$trust -verify_ip $ip $cert | complete | checked "Checking certificate IP" | ignore
  }
}

def issue-lab-cert [entry: record, root: record] {
  let cert = $entry.config
  let name = $entry.name
  let directory = mktemp -d --tmpdir idr-lab-cert.XXXXXXXXXX | str trim
  mut issued = {}
  try {
    let key = if $entry.state == "renew" { $entry.privateKey } else {
      ^openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 | complete | checked "Generating a certificate key"
    }
    let key_file = $directory | path join key
    $key | save $key_file
    let names = $cert.domains | each {|domain|
      if (is-ip $domain) { $"IP:($domain)" } else { $"DNS:($domain | ^idn2 --quiet | str trim)" }
    }
    # A common name holds 64 characters. Without one, the names are critical.
    let common = $names | where {|n| $n starts-with "DNS:" } | str replace "DNS:" "" | where {|n| ($n | str length) <= 64 } | get -o 0
    let extensions = $directory | path join extensions
    [
      $"subjectAltName=(if $common == null { 'critical,' })($names | str join ',')"
      "basicConstraints=critical,CA:FALSE"
      "keyUsage=critical,digitalSignature"
      "extendedKeyUsage=serverAuth"
    ] | str join "\n" | save $extensions
    let request = ^openssl req -new -key $key_file -subj (if $common == null { "/" } else { $"/CN=($common)" })
      | complete | checked "Requesting a lab certificate"
    # As long as a certificate that is renewed at a third of its life, which
    # is the default for one of 90 days.
    let leaf = $request
      | ^openssl x509 -req -CA $root.certificate -CAkey $root.key -set_serial $"0x(random binary 16 | encode hex)" -days ($cert.renewAfter * 3) -extfile $extensions
      | complete | checked "Issuing a lab certificate"
    let leaf_file = $directory | path join leaf
    $leaf | save $leaf_file
    ^openssl verify -CAfile $root.certificate -purpose sslserver $leaf_file | complete | checked "Checking the lab certificate" | ignore
    check-pair $name $leaf $key --replacing $entry.replacing?
    let now = date now | timestamp
    $issued = {ref: $entry.ref, fields: {
      $"($name)_cert": $leaf
      $"($name)_cert_key": $key
      $"($name)_cert_pem": ($leaf + $key)
      $"($name)_issue_date_unencrypted": $now
      $"($name)_key_date_unencrypted": ($entry.keyDate? | default $now | timestamp)
      $"($name)_acme_server_unencrypted": (acme-server $cert)
      $"($name)_domains_unencrypted": $cert.domains
    }}
    # The cleanup takes what this block gives for its error.
    null
  } finally {|error|
    rm -rf $directory
    if $error != null { error make $error }
  }
  $issued
}

def issue-cert [entry: record] {
  let cert = $entry.config
  let name = $entry.name
  let server = acme-server $cert
  let cert_env = $cert.envRename | items {|k,v| {$k: ($env | get $v)}} | reduce --fold {} {|it acc| $acc | merge $it}
    | merge (if $cert.acmeRoot? != null {{LEGO_CA_CERTIFICATES: $cert.acmeRoot}} else {{}})

  with-env ($cert_env | upsert LEGO_PATH (lego-path $server)) {
    let flags = $cert.legoFlags ++ (if "--dns" not-in $cert.legoFlags or "--dns.propagation.wait" in $cert.legoFlags {[]} else {[
      "--dns.propagation.wait"
      "180s"
    ]})
    # Two declarations can have the same first domain and different keys.
    let cert_id = $"idr-($entry.ref | hash sha256 | str substring 0..<32)"
    let directory = $env.LEGO_PATH | path join certificates
    let base = $directory | path join $cert_id
    let reuse = if $entry.state == "renew" {
      mkdir $directory
      # Lego reads --private-key for an initial order, --reuse-key for
      # cached orders. Restore the pinned key from SOPS for either path.
      $entry.privateKey | save-atomic $"($base).key"
      ["--private-key" $"($base).key" "--reuse-key"]
    } else { [] }

    # The order does not name the certificate it replaces: an authority
    # refuses that from another account, as after a change of `email`.
    do --capture-errors {
      let webroot = ($env.LEGO_HTTP_WEBROOT? | default "") != "" or ($flags | any {|f| $f == "--http.webroot" or ($f | str starts-with "--http.webroot=")})
      let lego = if $webroot { $env.IDR_LEGO_WEBROOT } else { "lego" }
      ^$lego run --server $server --cert.name $cert_id --renew-force --ari-disable --force-cert-domains --no-random-sleep --pem -a -m $cert.email ...$reuse ...$flags ...($cert.domains | each {|d| ["-d" $d]} | flatten)
    }

    validate-chain $base $cert.domains
    let leaf = open --raw $"($base).crt"
    let key = if $entry.state == "renew" { $entry.privateKey } else { open --raw $"($base).key" }
    check-pair $name $leaf $key --replacing $entry.replacing?
    let now = date now | timestamp
    {ref: $entry.ref, fields: {
      $"($name)_cert": $leaf
      $"($name)_cert_key": $key
      $"($name)_cert_pem": ($leaf + $key)
      $"($name)_issue_date_unencrypted": $now
      $"($name)_key_date_unencrypted": ($entry.keyDate? | default $now | timestamp)
      $"($name)_acme_server_unencrypted": $server
      $"($name)_domains_unencrypted": $cert.domains
    }}
  }
}

# A selected issuer can affect its entire tree, even when only one leaf
# is named on the command line. The manifest has already excluded cycles.
def root [manifest: record, ref: string] {
  mut current = $ref
  loop {
    let issuer = $manifest | get $current | get -o issuer
    if $issuer == null { return $current }
    $current = $issuer
  }
}

def seconds [value: any] {
  if $value == null { return null }
  ($value | into duration | into int) // 1_000_000_000
}

def private-fields [entry: record] {
  let suffixes = if $entry.config.ca {
    [_ca_key _ca_cert_unencrypted _chain_unencrypted _trust_unencrypted]
      | append (if $entry.config.next { [_next_ca_key _next_ca_cert_unencrypted _next_ca_prepared_unencrypted] } else { [] })
  } else { [_cert_key _leaf _cert _cert_pem] }
  $suffixes | append [_pki_unencrypted _issue_date_unencrypted] | each {|suffix| $entry.name + $suffix }
}

# Read each selected file once, even if it holds both private and ACME
# certificates. Nothing is published until all changes are verified.
def inspect-file [group: record, force: bool, initialize: bool] {
  let file = $group.file
  let original = current $file
  let saved = if $original == null { {} } else { $original | decode $file }
  let acme = $group.entries | where root == null | each {|entry|
    # Initializing issues a missing certificate and renews none.
    if $initialize and $"($entry.name)_issue_date_unencrypted" in $saved { return null }
    mut state = cert-state $entry.name $entry.config $saved $force
    if $state == "issue" and $"($entry.name)_issue_date_unencrypted" in $saved and ($entry.config.blocked? | default [] | is-not-empty) {
      let message = $"Cannot rotate ($entry.ref): ($entry.config.blocked | str join ', ')"
      if $force { error make {msg: $message} }
      print --stderr $message
      $state = cert-state $entry.name ($entry.config | update rotate null) $saved false
    }
    if $state == "current" {
      print $"Certificate ($entry.name) already up to date."
      return null
    }
    $entry | insert state $state
  }
  let private = $group.entries | where root != null
  if ($private | is-empty) and ($acme | is-empty) { return null }
  let acme_keys = $acme | each {|entry|
    let name = $entry.name
    [$"($name)_cert" $"($name)_cert_key" $"($name)_cert_pem"]
  } | flatten
  let required = $private | each {|e|
    let prior = $saved | get -o $"($e.name)_pki_unencrypted"
    let extend = ($e.config.issuerRetention? | default 0) > ($prior.localRetention? | default 0)
    {root: $e.root, keys: (private-fields $e), extend: $extend}
  }
  let expected = $required | get keys | flatten | append $acme_keys
  let missing = $expected | where {|key| $key not-in $saved }
  let needed = $required | where {|e| $e.extend or ($e.keys | any {|k| $k in $missing })} | get root
  check-missing $file $original $missing
  for key in ($expected | where {|k| $k in $saved and not ($k | str ends-with "_unencrypted") }) {
    if not ($saved | get $key | str starts-with "ENC[AES256_GCM,") {
      error make {msg: $"Expected encrypted ($file)#($key)"}
    }
  }
  {file: $file, original: $original, private: $private, changes: $acme, keys: $acme_keys, needed: $needed}
}

def private-updates [files: list, selected: list, force: bool, initialize: bool] {
  let denied = $files | where data == null | each {|f| $f.private | get root } | flatten
  let entries = $files | get private | flatten | where {|e| $e.root not-in $denied}
  let refs = $entries | where {|e| $e.ref in $selected} | each {|e| $e.ref}
  if ($refs | is-empty) { return {} }
  let certificates = $entries | each {|e|
    mut cert = $e.config
    if $cert.ca { $cert.retainFor = seconds $cert.retainFor }
    if $cert.rotate != null { $cert.rotate.interval = seconds $cert.rotate.interval? }
    {ref: $e.ref, cert: $cert}
  } | transpose -rd
  let sources = $entries | get config.sopsFile | uniq
  let data = $files | where {|f| $f.file in $sources} | select file data | transpose -rd
  let follow = $entries | reduce --fold {} {|e, all|
    let change = followed $e.ref
    if $change == null { $all } else { $all | insert $e.ref $change }
  }
  let result = {certificates: $certificates, selected: $refs, files: $data, force: $force, initialize: $initialize, follow: $follow}
    | to json --raw | ^$env.IDR_PRIVATE_PKI | complete
  if $result.exit_code != 0 { error make {msg: $"Private certificate issuance failed: ($result.stderr | str trim)"} }
  if $result.stderr != "" { print --stderr --no-newline $result.stderr }
  let patches = try { $result.stdout | from json } catch { error make {msg: "Invalid private certificate response"} }
  $patches | reduce --fold {} {|patch, changes| $changes | insert $patch.file $patch }
}

def prepare [file: record, directory: path, policy: record, force: bool, initialize: bool, patches: record] {
  let patch = $patches | get -o $file.file | default {updates: {}, drop: []}
  if ($file.changes | is-empty) and ($patch.updates | is-empty) and ($patch.drop | is-empty) { return null }
  let fields = $patch.updates | columns | where {|k| not ($k | str ends-with "_unencrypted") } | append $file.keys
  let plan = stage $file.file $directory $policy $force $initialize $fields --baseline $file
  if $plan == null { return {inaccessible: true} }
  $plan | merge {changes: $file.changes, patch: $patch, inaccessible: false}
}

def issue [plans: list] {
  let due = $plans | each {|plan|
    $plan.changes | where state != "domains" | each {|e|
      let saved = $plan.data
      if $e.state != "renew" { return ($e | insert replacing ($saved | get -o $"($e.name)_cert_key")) }
      $e | merge {
        privateKey: ($saved | get $"($e.name)_cert_key")
        keyDate: ($saved | get -o $"($e.name)_key_date_unencrypted" | default ($saved | get $"($e.name)_issue_date_unencrypted"))
      }
    }
  } | flatten
  if ($due | is-empty) { return {} }
  let root = lab-root
  if $root != null {
    return ($due | each {|cert| issue-lab-cert $cert $root } | transpose -rd)
  }
  if "LEGO_PATH" not-in $env {
    $env.LEGO_PATH = $env.PRJ_DATA_DIR? | default ($env.PWD | path join ".data") | path join "lego" | path expand
  }
  mkdir $env.LEGO_PATH
  # Lego has one account per issuer and email. Register each new account
  # once before issuing other orders concurrently.
  let bootstrap = $due | each {|cert| {server: (acme-server $cert.config), email: $cert.config.email}} | uniq | where {|account| not (account-exists $account.server $account.email)} | each {|account|
    $due | where {|cert| (acme-server $cert.config) == $account.server and $cert.config.email == $account.email} | first | get ref
  }
  let first = $due | where {|cert| $cert.ref in $bootstrap} | each {|cert| issue-cert $cert}
  let others = $due | where {|cert| $cert.ref not-in $bootstrap} | par-each {|cert| issue-cert $cert}
  $first | append $others | transpose -rd
}

def candidate [plan: record, issued: record, force: bool] {
  mut updates = $plan.patch.updates
  for entry in $plan.changes {
    let name = $entry.name
    if $entry.state == "domains" {
      $updates = $updates | insert $"($name)_domains_unencrypted" $entry.config.domains
    } else {
      $updates = $updates | merge ($issued | get $entry.ref)
    }
    if $force and $entry.state == "issue" and $"($name)_issue_date_unencrypted" in $plan.data {
      $updates = $updates | insert $"($name)_force_unencrypted" (random uuid)
    }
  }
  publish-candidate $plan $updates $plan.patch.drop
}

def update-batch [available: list, selected: list, force: bool, initialize: bool] {
  let refs = $selected | each {|e| $e.ref}
  let roots = $selected | each {|e| $e.root} | uniq
  # Initializing fills in what needs no provider: private authorities, and
  # with the lab root also what ACME would issue.
  let local = not $initialize or (lab-root) != null
  let files = $available | where {|e| $e.root in $roots or ($local and $e.ref in $refs)}
    | group-by {|entry| $entry.config.sopsFile} | transpose file entries
    | each {|group| inspect-file $group $force $initialize }
  if ($files | is-empty) { return }
  hide-env -i SOPS_AGE_RECIPIENTS SOPS_KMS_ARN SOPS_GCP_KMS_IDS SOPS_HUAWEICLOUD_KMS_IDS SOPS_AZURE_KEYVAULT_URLS SOPS_VAULT_URIS SOPS_PGP_FP
  let needed = if $initialize { $files | get needed | flatten | uniq } else { $roots }
  let snapshots = $files | each {|f|
    let entries = $f.private | where {|e| $e.root in $needed}
    if ($entries | is-empty) and ($f.changes | is-empty) { return null }
    let data = if $f.original == null { {} } else { decrypt $f.file $initialize }
    $f | merge {private: $entries, data: $data}
  }
  if ($snapshots | is-empty) { return }
  let patches = private-updates $snapshots $refs $force $initialize
  let policy = open (sops-policy)
  let directory = mktemp -d --tmpdir idr-certs.XXXXXXXXXX | str trim
  try {
    let plans = $snapshots | enumerate | each {|f|
      prepare $f.item ($directory | path join ($f.index | into string)) $policy $force $initialize $patches
    }
    if ($plans | is-empty) or ($plans | any {|plan| $plan.inaccessible }) { return }
    let issued = issue $plans
    let updates = $plans | each {|plan| candidate $plan $issued $force}
    for update in $snapshots {
      if (current $update.file) != $update.original {
        error make {msg: $"($update.file) changed during issuance. Refusing to overwrite it."}
      }
    }
    for update in $updates {
      open --raw $update.candidate | save-atomic $update.file
      git add -- $update.file
      print $"Updated ($update.file)"
    }
    # A first certificate replaces none.
    for plan in $plans {
      let before = $plan.data
      for entry in ($plan.changes | where {|e| $e.state != "domains" and $"($e.name)_issue_date_unencrypted" in $before }) {
        report-rotated $entry.ref (if $entry.state == "renew" { "renew" } else { "rotate" })
      }
      let changed = $plan.patch.updates
      for entry in ($snapshots | where file == $plan.file | get private | flatten | where {|e| $"($e.name)_issue_date_unencrypted" in $before }) {
        let fields = if $entry.config.ca { [_ca_key _ca_cert_unencrypted] } else { [_cert_key _leaf] } | each {|suffix| $entry.name + $suffix }
        if $fields.0 in $changed {
          report-rotated $entry.ref
        } else if $fields.1 in $changed {
          report-rotated $entry.ref "renew"
        }
      }
    }
  } finally {|error|
    rm -rf $directory
    if $error != null { error make $error }
  }
}

def main [
  --force
  --initialize
  --lab # Issue the certificates of lab machines.
  ...cert_names: string
] {
  umask rwx------ | ignore
  ulimit --core-size 0
  if $initialize and $force { error make {msg: "Use --initialize separately from a rotation."} }
  $env.PRJ_ROOT = $env.PRJ_ROOT? | default $env.PWD
  cd $env.PRJ_ROOT
  let cert_names = if (lab) { $cert_names | each {|name| $name | lab-name } } else { $cert_names }
  let manifest = open $env.IDR_CERTS_FILE
  let available = $manifest | transpose ref config | each {|e|
    let family = if ($e.config.private? | default false) { root $manifest $e.ref }
    $e | merge {name: $e.config.name, root: $family}
  }
  # A lab machine can be configured without a certificate of its machine.
  let named = if (following) {
    $cert_names | where {|selector| $available | any {|e| $selector in [$e.ref $e.name] } }
  } else { $cert_names }
  if ($cert_names | is-not-empty) and ($named | is-empty) { return }
  let selected = if ($named | is-empty) { $available } else {
    $named | uniq | each {|selector|
      let found = $available | where {|e| $selector in [$e.ref $e.name]}
      if ($found | is-empty) { error make {msg: $"Unknown certificate ($selector)"} }
      if ($found | length) > 1 { error make {msg: $"Ambiguous certificate ($selector). Choose one of ($found.ref | str join ', ')" } }
      $found.0
    } | uniq-by ref
  }
  let private = $selected | where root != null
  let public = $selected | where root == null
  if $force or $initialize or ($private | is-empty) or ($public | is-empty) {
    update-batch $available $selected $force $initialize
    return
  }
  # A failed remote order must not discard a private rollover, and a
  # private policy error must not prevent renewal of a public certificate.
  # Each pass reads the current file, including any shared SOPS document.
  let errors = [$private $public] | each {|batch|
    try {
      update-batch $available $batch false false
      null
    } catch {|err| $err.msg }
  }
  if ($errors | is-not-empty) { error make {msg: ($errors | str join "\n")} }
}
