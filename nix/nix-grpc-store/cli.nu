# nix-grpc-store: Nix commands against a grpc:// store, by the name of a
# profile, and what is wrong when they fail. Profiles come from
# /etc/nix-grpc-store/profiles.json, or the file that NIX_GRPC_STORE_PROFILES
# names. Nothing here prints a token or a key: only the paths of their files
# and what a certificate or token says about its holder.

def profiles [] {
  let file = $env.NIX_GRPC_STORE_PROFILES? | default "/etc/nix-grpc-store/profiles.json"
  if not ($file | path exists) {
    error make {msg: $"No profiles at ($file): enable idr.nix-grpc-store.client, or set NIX_GRPC_STORE_PROFILES."}
  }
  open $file
}

def profile [name: string] {
  let all = profiles
  if $name not-in ($all | columns) {
    error make {msg: $"No profile ($name); there are: ($all | columns | str join ', ')"}
  }
  $all | get $name
}

def nix-command [] { $env.NIX_GRPC_NIX? | default "nix" }

# Where a user's own token for a profile is.
def user-token [name: string] {
  let state = $env.XDG_STATE_HOME? | default ($env.HOME | path join ".local" "state")
  $state | path join "nix-grpc-store" $"($name).token"
}

def uri-of [name: string] {
  let p = profile $name
  if $p.userToken {
    let token = user-token $name
    let separator = if ($p.uri | str contains "?") { "&" } else { "?" }
    let escaped = $token | url encode --all | str replace --all "%2F" "/"
    $"($p.uri)($separator)token-file=($escaped)"
  } else {
    $p.uri
  }
}

# The parameters of a store URI.
def parameters [uri: string] {
  let query = $uri | split row "?" | skip 1 | str join "?"
  if $query == "" { return {} }
  $query | split row "&" | each {|pair| $pair | split row "=" | {key: ($in.0 | url decode), value: ($in | skip 1 | str join "=" | url decode)} } | transpose -r -d
}

# What a JWT says about itself: its header and claims, never its signature.
def claims [file: string] {
  let parts = open --raw $file | str trim | split row "."
  if ($parts | length) != 3 { return null }
  try {
    $parts.1 | decode base64 --url --nopad | decode | from json
  } catch { null }
}

def describe-token [file: string] {
  if not ($file | path exists) { return {token: $file, problem: "missing"} }
  let c = try { claims $file } catch { return {token: $file, problem: "unreadable"} }
  if $c == null { return {token: $file, problem: "not a JWT"} }
  let left = if ($c.exp? | is-empty) { null } else { ($c.exp - ((date now | into int) / 1_000_000_000)) | math floor }
  {
    token: $file
    issuer: ($c.iss? | default "")
    subject: ($c.sub? | default "")
    audience: ($c.aud? | default "")
    expires_in_s: $left
    problem: (if $left != null and $left < -60 { "expired" } else { null })
  }
}

def describe-certificate [file: string] {
  if not ($file | path exists) { return {certificate: $file, problem: "missing"} }
  let subject = ^openssl x509 -in $file -noout -subject -nameopt RFC2253 | complete
  if $subject.exit_code != 0 { return {certificate: $file, problem: "not a PEM certificate"} }
  let uris = ^openssl x509 -in $file -noout -ext subjectAltName | complete | get stdout | parse --regex 'URI:(?<uri>[^,\s]+)' | get uri
  let valid = (^openssl x509 -in $file -noout -checkend 0 | complete).exit_code == 0
  {
    certificate: $file
    subject: ($subject.stdout | str trim | str replace "subject=" "")
    spiffe: ($uris | str join " ")
    problem: (if $valid { null } else { "expired" })
  }
}

# A credential's file that the client finds when the URI names none, as
# nix-grpc-store's client looks for it: the environment variable's, then the
# user's data directory, /run/nix-grpc-store and /var/lib/nix-grpc-store. The
# first that this user may read.
def discovered [variable: string, name: string] {
  let data = if $env.XDG_DATA_HOME? != null {
    $"($env.XDG_DATA_HOME)/nix-grpc-store/($name)"
  } else if $env.HOME? != null {
    $"($env.HOME)/.local/share/nix-grpc-store/($name)"
  } else { null }
  [
    {file: ($env | get --optional $variable), source: $"environment ($variable)"}
    {file: $data, source: "default location"}
    {file: $"/run/nix-grpc-store/($name)", source: "default location"}
    {file: $"/var/lib/nix-grpc-store/($name)", source: "default location"}
  ] | where {|c| ($c.file | is-not-empty) and ((^test -r $c.file | complete).exit_code == 0) } | get --optional 0
}

# The certificate and token that a call with this URI presents, with where
# each came from. An empty parameter counts as none, as for the client.
def credentials [uri_parameters] {
  let given = $uri_parameters | transpose key value | where value != "" | transpose -r -d
  let given = if ($given | is-empty) { {} } else { $given }
  let insecure = ($given.insecure? | default "false") in ["true" "1" "yes"]
  if $insecure { return {certificate: null, token: null} }
  let certificate = if "client-cert" in $given {
    {file: $given.client-cert, source: "uri"}
  } else if "token-file" in $given {
    # A token in the URI keeps the client from looking for a certificate.
    null
  } else {
    let cert = discovered NIX_GRPC_CLIENT_CERT client.crt
    let key = discovered NIX_GRPC_CLIENT_KEY client.key
    if $cert != null and $key != null { $cert } else { null }
  }
  let token = if "token-file" in $given {
    {file: $given.token-file, source: "uri"}
  } else {
    discovered NIX_GRPC_TOKEN_FILE token
  }
  {certificate: $certificate, token: $token}
}

# Why a call failed, from what Nix printed.
def classify [errors: string] {
  if ($errors | str contains "grpc:// stores are unavailable") {
    "plugin: the plugin has no build for this Nix; use the Nix that idr built it for, or add this Nix to idr.nix-grpc-store.client.nixPackages"
  } else if ($errors | str contains "don't know how to open Nix store") or ($errors | str contains "is not supported") {
    "plugin: this Nix loads no grpc:// plugin; enable idr.nix-grpc-store.client, or use nix-grpc"
  } else if ($errors | str contains "UNAUTHENTICATED") or ($errors | str contains "bearer token rejected") or ($errors | str contains "requires a TLS client certificate") {
    "authentication: the server did not accept the certificate or token"
  } else if ($errors | str contains "PERMISSION_DENIED") or ($errors | str contains "no access rule matches") {
    "authorization: the server knows the caller, whose role does not allow this"
  } else if ($errors | str contains "could not reach") {
    # The client's hint for this adds that it is not a certificate problem.
    "network: the server did not answer"
  } else if ($errors | str contains "certificate") or ($errors | str contains "Handshake") or ($errors | str contains "SSL") {
    "tls: the TLS handshake failed; check ca-cert and the server's name"
  } else if ($errors | str contains "UNAVAILABLE") {
    "network: the server did not answer"
  } else if ($errors | str contains "no connected, non-draining worker") {
    "capacity: no builder of that system and those features takes work"
  } else {
    "other"
  }
}

# Print a profile's store URI.
def "main uri" [profile: string] {
  print (uri-of $profile)
}

# Get a user's own token for a profile from its issuer.
def "main login" [profile: string] {
  let p = profile $profile
  if $p.login == null {
    error make {msg: $"Profile ($profile) has no login: it uses the machine's credentials."}
  }
  let out = user-token $profile
  let audience = if $p.login.audience == null { [] } else { ["--parameter" $"audience=($p.login.audience)"] }
  let device = if $p.login.flow == "device" { ["--device"] } else { [] }
  # It asks for openid by itself.
  let scopes = $p.login.scopes | where {|s| $s != "openid" } | each {|s| ["--scope" $s] } | flatten
  let tokens = (^idr-oidc-login --issuer $p.login.issuer --client-id $p.login.clientId ...$audience ...$device ...$scopes --json) | from json
  let token = if $p.login.token == "id" { $tokens.id_token } else { $tokens.access_token }
  # mktemp makes a file that only the user reads; the rename replaces the
  # previous token at once.
  mkdir ($out | path dirname)
  let written = mktemp --tmpdir-path ($out | path dirname) $".($profile).XXXXXX"
  $token | save --force $written
  mv --force $written $out
}

# Check a profile: the plugin, the credentials that this user's calls
# present, from the URI, the environment or the usual places, and what the
# server makes of them.
def "main doctor" [profile: string] {
  let uri = uri-of $profile
  let found = credentials (parameters $uri)
  mut report = {profile: $profile, address: (profile $profile).address}
  if $found.certificate != null {
    $report = $report | insert certificate ((describe-certificate $found.certificate.file) | insert source $found.certificate.source)
  }
  if $found.token != null {
    $report = $report | insert token ((describe-token $found.token.file) | insert source $found.token.source)
  }
  let answer = ^(nix-command) --extra-experimental-features nix-command store info --json --store $uri | complete
  if $answer.exit_code == 0 {
    let info = $answer.stdout | from json
    # `trusted` is true or 1, as the Nix release writes it.
    $report = $report | insert server {reached: true, trusted: (($info.trusted? | default false) in [true 1])}
  } else {
    $report = $report | insert server {reached: false, problem: (classify $answer.stderr), detail: ($answer.stderr | lines | where {|l| $l =~ "error|warning|hint" } | str join "\n")}
  }
  print ($report | to json)
  if not $report.server.reached { exit 1 }
}

# Build on the store's side, with derivations from this machine: the outputs
# stay there. Arguments follow `nix build`'s own.
def --wrapped "main build" [profile: string, ...arguments] {
  ^(nix-command) --extra-experimental-features nix-command build --store (uri-of $profile) --eval-store auto ...$arguments
}

# Copy paths to the store.
def --wrapped "main copy-to" [profile: string, ...arguments] {
  ^(nix-command) --extra-experimental-features nix-command copy --to (uri-of $profile) ...$arguments
}

# Copy paths from the store to this machine.
def --wrapped "main copy-from" [profile: string, ...arguments] {
  ^(nix-command) --extra-experimental-features nix-command copy --from (uri-of $profile) ...$arguments
}

# Run any Nix command against the store. --store comes first: after `--` or
# `-c`, it would be an argument of the program that Nix runs.
def --wrapped "main nix" [profile: string, ...arguments] {
  ^(nix-command) --extra-experimental-features nix-command --store (uri-of $profile) ...$arguments
}

def main [] {
  print "nix-grpc-store uri|login|doctor|build|copy-to|copy-from|nix <profile> [arguments]"
}
