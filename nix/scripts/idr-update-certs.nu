use idr-common.nu [save-atomic]
use idr-sops.nu [patch]

# The directory that issues a certificate: its own, or Lego'"'"'s.
def acme-server [cert: record] {
  $cert.acmeServer? | default ($env.LEGO_SERVER? | default "https://acme-v02.api.letsencrypt.org/directory")
}

# "due" to issue, "domains" to only save the domains, or "current". A
# certificate authority is due like a certificate, and made here.
def cert-state [cert_name: string, cert: record] {
  let sops_file = $cert.sopsFile
  if not ($sops_file | path exists) {
    return "due"
  }

  let saved = open $sops_file
  let issue_date = $saved | get -o $"($cert_name)_issue_date_unencrypted" | default ""
  let authority = ($saved | get -o $"($cert_name)_ca_cert_unencrypted") != null
  # What was a certificate authority and is declared as a certificate, or the
  # other way, is issued anew.
  if $issue_date == "" or $authority != $cert.ca or ($issue_date | into datetime) + ($cert.renewAfter * 1day) <= (date now) {
    return "due"
  }
  let declared = $cert.domains | sort
  if $cert.ca {
    return (if ($saved | get -o $"($cert_name)_domains_unencrypted" | default [] | sort) == $declared { "current" } else { "due" })
  }
  # Older entries came from the environment's directory.
  let issuer = $saved | get -o $"($cert_name)_acme_server_unencrypted" | default (acme-server {})
  if $issuer != (acme-server $cert) { return "due" }
  let domains = $saved | get -o $"($cert_name)_domains_unencrypted"
  if $domains != null {
    return (if ($domains | sort) == $declared { "current" } else { "due" })
  }
  # Saved without its domains: read them from the certificate.
  if (cert-domains $cert_name $sops_file | sort) == $declared { "domains" } else { "due" }
}

# The DNS names of a saved certificate.
def cert-domains [cert_name: string, sops_file: string] {
  sops decrypt --extract $'["($cert_name)_cert"]' $sops_file
  | openssl x509 -noout -ext subjectAltName
  | lines | skip 1 | str join ","
  | split row "," | str trim
  | where {|name| $name starts-with "DNS:"}
  | str replace "DNS:" ""
}

# Merges values into a SOPS file, removes the dropped ones, and stages it.
def save-secrets [sops_file: string, values: record, drop: list<string> = []] {
  if ($sops_file | path exists) {
    if not (patch $sops_file $values --drop $drop) {
      error make {msg: $"Could not decrypt ($sops_file)"}
    }
  } else {
    let encrypted = $values | to json | sops encrypt --input-type json --filename-override $sops_file | complete
    if $encrypted.exit_code != 0 {
      error make {msg: $"Could not encrypt ($sops_file): ($encrypted.stderr | str trim)"}
    }
    $encrypted.stdout | save-atomic $sops_file
  }

  git add -- $sops_file
}

# What a certificate authority may sign for, as OpenSSL's nameConstraints:
# the given names and addresses, and no address of a family that has none.
def name-constraints [names: list<string>] {
  let v4 = $names | where {|name| $name =~ '^[0-9]+(\.[0-9]+){3}$'}
  let v6 = $names | where {|name| $name =~ ':'}
  let dns = $names | where {|name| $name not-in $v4 and $name not-in $v6}
  [
    # A leading "*." for the names below a domain only, as a leading dot
    # says; no dot at the end, which some verifiers refuse.
    ...($dns | each {|name| $"permitted;DNS:($name | str replace --regex '^\*\.' '.' | str trim --right --char '.')"})
    ...($v4 | each {|name| $"permitted;IP:($name)/255.255.255.255"})
    ...($v6 | each {|name| $"permitted;IP:($name)/ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"})
    ...(if ($v4 | is-empty) { ["excluded;IP:0.0.0.0/0.0.0.0"] } else { [] })
    ...(if ($v6 | is-empty) { ["excluded;IP:::/::"] } else { [] })
    # Without a name, none: a name that no host has.
    ...(if ($dns | is-empty) { ["permitted;DNS:none.invalid"] } else { [] })
  ] | str join ","
}

# Makes a certificate authority and saves it: its key, and unencrypted its
# certificate, which never expires. Those that hold the key replace what the
# previous authority signed by themselves, so nothing of it is kept.
def make-authority [cert_name: string, cert: record] {
  let dir = mktemp --directory
  [
    "[req]"
    "prompt = no"
    "distinguished_name = name"
    "x509_extensions = extensions"
    "[name]"
    # No two authorities share a name: a program that looks its trusted
    # certificates up by name finds only one of those that do.
    $"CN = ($cert_name | str substring 0..<27) (random uuid)"
    "[extensions]"
    "basicConstraints = critical, CA:TRUE"
    "keyUsage = critical, keyCertSign, cRLSign"
    "subjectKeyIdentifier = hash"
    ...(if ($cert.domains | is-empty) { [] } else { [$"nameConstraints = critical, (name-constraints $cert.domains)"] })
  ] | str join "\n" | save $"($dir)/config"
  let made = do {
    (openssl req -x509 -config $"($dir)/config" -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc
      -not_after 99991231235959Z -keyout $"($dir)/key" -out $"($dir)/cert")
  } | complete
  let result = if $made.exit_code == 0 {
    {cert: (open --raw $"($dir)/cert"), key: (open --raw $"($dir)/key")}
  }
  rm --recursive $dir
  if $result == null {
    error make {msg: $"Could not make certificate authority ($cert_name): ($made.stderr | str trim)"}
  }
  save-secrets $cert.sopsFile {
    $"($cert_name)_ca_key": $result.key
    $"($cert_name)_ca_cert_unencrypted": $result.cert
    $"($cert_name)_issue_date_unencrypted": (date now | format date "%+")
    $"($cert_name)_domains_unencrypted": $cert.domains
  } [$"($cert_name)_cert" $"($cert_name)_cert_key" $"($cert_name)_cert_pem" $"($cert_name)_acme_server_unencrypted"]
  print $"Certificate authority ($cert_name): made."
}

# Lego keys accounts by host and certificates by first domain. Separate
# directories, including two provisioners on the same host.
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

  let account_file_exists = [$account_dir "account.json"] | path join | path exists
  let key_file_exists = [$account_dir $"($email).key"] | path join | path exists
  $account_file_exists and $key_file_exists
}

def issue-cert [cert_name: string, cert: record] {
  let server = acme-server $cert
  let cert_env = $cert.envRename | items {|k,v| {$k: ($env | get $v)}} | reduce --fold {} {|it acc| $acc | merge $it}
    | merge (if $cert.acmeRoot? != null {{LEGO_CA_CERTIFICATES: $cert.acmeRoot}} else {{}})

  with-env ($cert_env | upsert LEGO_PATH (lego-path $server)) {
    let flags = $cert.legoFlags ++ (if "--dns" not-in $cert.legoFlags or "--dns.propagation.wait" in $cert.legoFlags {[]} else {[
      "--dns.propagation.wait"
      "180s"
    ]})

    # A certificate that is due here is issued now, for exactly its declared
    # domains: Lego's own renewal window, its merging of the saved
    # certificate's domains and its random delay off a terminal do not apply.
    do --capture-errors {
      let webroot = ($env.LEGO_HTTP_WEBROOT? | default "") != "" or ($flags | any {|f| $f == "--http.webroot" or ($f | str starts-with "--http.webroot=")})
      let lego = if $webroot { $env.IDR_LEGO_WEBROOT } else { "lego" }
      ^$lego run --server $server --renew-force --force-cert-domains --no-random-sleep --pem -a -m $cert.email ...($flags) ...($cert.domains | each {|d| ["-d" $d]} | flatten)
    }

    {cert_name: $cert_name, cert: $cert, server: $server, path: $env.LEGO_PATH}
  }
}

def save-cert [issued: record] {
  let cert_name = $issued.cert_name
  let cert = $issued.cert
  let sops_file = $cert.sopsFile
  let first_domain = ($cert.domains | first | str replace --all "*" "_")
  let cert_value = (open --raw $"($issued.path)/certificates/($first_domain).crt")
  let cert_key = (open --raw $"($issued.path)/certificates/($first_domain).key")
  let cert_pem = (open --raw $"($issued.path)/certificates/($first_domain).pem")

  save-secrets $sops_file {
    $"($cert_name)_cert": $cert_value
    $"($cert_name)_cert_key": $cert_key
    $"($cert_name)_cert_pem": $cert_pem
    $"($cert_name)_issue_date_unencrypted": (date now | format date "%+")
    $"($cert_name)_acme_server_unencrypted": $issued.server
    # Unencrypted, so that evaluation can read them.
    $"($cert_name)_domains_unencrypted": $cert.domains
  } [$"($cert_name)_ca_key" $"($cert_name)_ca_cert_unencrypted"]
}

def main [...cert_names: string] {
  umask rwx------ | ignore
  ulimit --core-size 0
  cd ($env.PRJ_ROOT? | default $env.PWD)
  let certs = open $env.IDR_CERTS_FILE
  let available_names = ($certs | columns)
  let requested_names = ($cert_names | uniq)
  let unknown_names = ($requested_names | where {|name| $name not-in $available_names})

  if not ($unknown_names | is-empty) {
    error make {msg: $"Unknown certificate names: ($unknown_names | str join ', ')"}
  }

  if "LEGO_PATH" not-in $env {
    $env.LEGO_PATH = $env.PRJ_DATA_DIR? | default ($env.PWD | path join ".data") | path join "lego" | path expand
  }
  mkdir $env.LEGO_PATH

  let selected_certs = $certs | transpose name config | where {|cert|
    ($requested_names | is-empty) or $cert.name in $requested_names
  }
  let states = $selected_certs | each {|cert| $cert | insert state (cert-state $cert.name $cert.config)}
  for cert in ($states | where state == "current") {
    print $"Certificate ($cert.name) already up to date."
  }
  for cert in ($states | where state == "domains") {
    save-secrets $cert.config.sopsFile {$"($cert.name)_domains_unencrypted": $cert.config.domains}
    print $"Certificate ($cert.name): saved its domains."
  }
  for cert in ($states | where {|cert| $cert.config.ca and $cert.state == "due"}) {
    make-authority $cert.name $cert.config
  }
  let due_certs = $states | where {|cert| not $cert.config.ca and $cert.state == "due"}
  if ($due_certs | is-empty) {
    return
  }

  # Lego has no account-only registration command. Issue one real certificate
  # per ACME account serially, so a missing account is initialized once, then
  # issue the remaining certificates in parallel.
  let bootstrap_names = ($due_certs | each {|cert| {server: (acme-server $cert.config), email: $cert.config.email}} | uniq | where {|account| not (account-exists $account.server $account.email)} | each {|account|
    $due_certs | where {|cert| (acme-server $cert.config) == $account.server and $cert.config.email == $account.email} | first | get name
  })

  let bootstrap_issued = ($due_certs | where {|cert| $cert.name in $bootstrap_names} | each {|cert| issue-cert $cert.name $cert.config})
  let parallel_certs = $due_certs | where {|cert| $cert.name not-in $bootstrap_names}
  let parallel_issued = if ($parallel_certs | is-empty) { [] } else {
    $parallel_certs | par-each {|cert| issue-cert $cert.name $cert.config}
  }

  # Multiple certificates can share one encrypted file. Save serially so
  # concurrent sops writes cannot overwrite one another.
  $bootstrap_issued | append $parallel_issued | each {|issued| save-cert $issued}
}
