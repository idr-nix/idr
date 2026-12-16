# Issues a member's certificate with the cluster's certificate authority, as
# root: before etcd starts, each day, and when the authority changes. etcd
# reads the served files again at each handshake, so nothing restarts.
#
# A generated authority supplies the whole presentation chain. With a
# bare authority file, the member keeps its key to sign the next one.

def must [what: string] {
  let result = $in
  if $result.exit_code != 0 {
    error make {msg: $"Could not ($what): ($result.stderr | str trim)"}
  }
  $result.stdout
}

def fingerprint [certificate: string] {
  ^openssl x509 -in $certificate -noout -fingerprint -sha256 | complete | must $"read ($certificate)" | str trim
}

# Replaces the file at once.
def put [path: string, mode: string] {
  let fresh = $"($path).new"
  $in | save --force --raw $fresh
  ^chmod $mode $fresh
  ^mv -T $fresh $path
}

# The cross-certificates of a directory, the newest first: the files that this
# program numbered, and no other.
def numbered [directory: string] {
  ls $directory | get name | where {|file| ($file | path basename) =~ '^[0-9]{12}\.pem$' } | sort --reverse
}

def alternative [name: string] {
  # An IPv6 address may come in the brackets of a URL.
  # Nor the dot at the end of a full name, which the authority's limit has not.
  let bare = $name | str trim --left --char '[' | str trim --right --char ']' | str trim --right --char '.'
  if $bare =~ '^[0-9]+(\.[0-9]+){3}$' or $bare =~ ':' { $"IP:($bare)" } else { $"DNS:($bare)" }
}

def presentation [state: string, authority: string, bundle: string, root: bool, key: string, keep: int] {
  let crosses = $state | path join cross
  if $bundle != "" {
    # A self-signed root would terminate verification before a client
    # could find the signature by its preceding authority.
    let pem = open --raw $bundle
    let first = open --raw $authority | str trim
    if not ($pem | str starts-with $first) { error make {msg: "Inconsistent authority chain"} }
    let chain = if $root { $pem | str substring ($first | str length).. | str trim --left } else { $pem }
    rm -f ($state | path join ca.key) ($state | path join ca.key.incoming)
    # A member adopting its existing root may already serve signatures
    # for older clients. Keep only those public links until this root
    # changes or a published chain replaces them.
    let held = $state | path join ca.pem
    if $root and ($chain | is-empty) and ($held | path exists) and ($crosses | path exists) and (fingerprint $held) == (fingerprint $authority) {
      return (numbered $crosses | first $keep | each {|file| open --raw $file } | str join)
    }
    rm -rf $crosses $held
    return $chain
  }
  mkdir $crosses
  let held = $state | path join ca.pem
  let held_key = $state | path join ca.key

  # A run that was cut short may have left the key of another authority.
  let paired = (
    ($held | path exists) and ($held_key | path exists)
    and (^openssl x509 -in $held -noout -pubkey | complete).stdout == (^openssl pkey -in $held_key -pubout | complete).stdout
  )
  # A run that was cut short after it signed has the signature already.
  let newest = numbered $crosses | first 1
  let signed = ($newest | is-not-empty) and (
    (^openssl x509 -in ($newest | first) -noout -pubkey | complete).stdout == (^openssl x509 -in $authority -noout -pubkey | complete).stdout
    and ($held | path exists) and (^openssl verify -CAfile $held ($newest | first) | complete).exit_code == 0
  )
  if $paired and not $signed and (fingerprint $held) != (fingerprint $authority) {
    # Numbered: newest first by name, whatever the clock does.
    let last = numbered $crosses | each {|file| $file | path basename | str replace ".pem" "" | into int } | append 0 | math max
    let cross = $crosses | path join $"($last + 1 | fill --alignment right --character '0' --width 12).pem"
    # Valid from an hour ago, for clients whose clock is behind.
    let since = (date now) - 1hr | date to-timezone UTC | format date "%Y%m%d%H%M%SZ"
    # The new root's own key identifier would point clients at itself.
    let extensions = $state | path join cross.ext
    "authorityKeyIdentifier=keyid,issuer" | save --force $extensions
    (^openssl x509 -in $authority -CA $held -CAkey $held_key -extfile $extensions -not_before $since -not_after 99991231235959Z -out $"($cross).new"
      | complete | must "sign the new authority with the replaced one" | ignore)
    ^mv -T $"($cross).new" $cross
    print "The certificate authority changed: clients of the replaced one are served through a cross-certificate."
  }
  # The certificate first: with only it replaced, the pair does not match,
  # and the next run signs nothing with it.
  open --raw $authority | put $held "0644"
  $key | put $held_key "0600"
  let kept = numbered $crosses
  $kept | skip $keep | each {|file| rm $file } | ignore

  numbered $crosses | first $keep | each {|file| open --raw $file } | str join
}

def main [
  directory: string    # the member's directory
  authority: string    # the authority's certificate
  bundle: string       # published chain, or empty for a bare authority
  root: bool           # whether the first certificate is a root
  group: string        # the group that reads the served key
  keep: int            # cross-certificates to keep
  days: int            # the certificate's validity
  metrics: string      # a file for the certificate's expiry as a metric, or ""
  ...names: string     # the names and addresses that clients connect to
] {
  umask rwx------ | ignore
  # Only root enters the state; the group reads what is served.
  let state = $directory | path join state
  let served = $directory | path join served
  mkdir $directory $state $served
  ^chmod 0755 $directory
  ^chmod 0700 $state
  ^chgrp $group $served
  ^chmod 0750 $served
  # Check the same key snapshot that will sign the leaf. A deployment
  # may replace the file while this run is in progress.
  let signing = open --raw ($env.CREDENTIALS_DIRECTORY | path join authority)
  let pub = $signing | ^openssl pkey -pubout -passin pass: | complete | must "read the authority key"
  if (^openssl x509 -in $authority -noout -pubkey | complete | must "read the authority") != $pub {
    error make {msg: "The signing key does not match the configured etcd authority."}
  }
  let leaf = $state | path join leaf.pem
  let leaf_key = $state | path join leaf.key
  let leaf_names = $state | path join leaf.names
  # What the certificate is issued for: with other names or another validity,
  # it is issued again.
  let issued_for = $"(fingerprint $authority) ($days) ($names | str join ',')"
  let usable = (
    ($leaf | path exists) and ($leaf_key | path exists) and ($leaf_names | path exists)
    and (open --raw $leaf_names | str trim) == $issued_for
    and (^openssl verify -partial_chain -CAfile $authority $leaf | complete).exit_code == 0
    # The key of this certificate, not of one that a run cut short began.
    and (^openssl x509 -in $leaf -noout -pubkey | complete).stdout == (^openssl pkey -in $leaf_key -pubout | complete).stdout
    # Issued less than half a day ago: each daily run, whenever it starts
    # within its hour, issues again.
    and (^openssl x509 -in $leaf -noout -checkend ($days * 86400 - 43200) | complete).exit_code == 0
  )
  if not $usable {
    let request = $state | path join leaf.csr
    let extensions = $state | path join leaf.ext
    (^openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc -subj "/O=idr etcd"
      -keyout $"($leaf_key).new" -out $request | complete | must "make the member's key" | ignore)
    [
      "basicConstraints=critical,CA:FALSE"
      "keyUsage=critical,digitalSignature"
      "extendedKeyUsage=serverAuth"
      $"subjectAltName=($names | each {|name| alternative $name } | str join ',')"
    ] | str join "\n" | save --force $extensions
    let from = (date now) - 1hr | date to-timezone UTC | format date "%Y%m%d%H%M%SZ"
    let deadline = if (^openssl x509 -in $authority -noout -checkend ($days * 86400) | complete).exit_code == 0 {
      (date now) + ($days * 1day)
    } else {
      ^openssl x509 -in $authority -noout -enddate | complete | must "read the authority's expiry" | str trim | str replace "notAfter=" "" | into datetime
    }
    let until = $deadline | date to-timezone UTC | format date "%Y%m%d%H%M%SZ"
    ($signing | ^openssl x509 -req -in $request -CA $authority -CAkey /dev/stdin -not_before $from -not_after $until -extfile $extensions
      -out $"($leaf).new" | complete | must "issue the member's certificate" | ignore)
    # OpenSSL also signs a name that the authority does not permit, and that
    # clients then refuse. Whatever the time: the clock may still be behind.
    (^openssl verify -no_check_time -partial_chain -CAfile $authority $"($leaf).new"
      | complete | must $"issue a certificate that the authority permits for ($names | str join ', '). List it in the authority's domains, run idr-update-certs and deploy" | ignore)
    ^mv -T $"($leaf_key).new" $leaf_key
    ^mv -T $"($leaf).new" $leaf
    $issued_for | save --force $leaf_names
    rm --force $request $extensions
  }
  # After the certificate is known to be good: a cross-certificate that leads
  # through an authority that does not permit the names would not permit them
  # either.
  let chain = presentation $state $authority $bundle $root $signing $keep

  let served_key = $served | path join key.pem
  let before = if ($served_key | path exists) { open --raw $served_key } else { "" }
  if $before != (open --raw $leaf_key) {
    open --raw $leaf_key | put $served_key "0640"
  }
  # Each time: a run cut short may have left the key to root alone.
  ^chgrp $group $served_key
  ^chmod 0640 $served_key
  (open --raw $leaf) + $chain | put ($served | path join cert.pem) "0644"

  if $metrics != "" {
    let ends = ^openssl x509 -in $leaf -noout -enddate | complete | must "read the certificate's end" | str trim | str replace "notAfter=" "" | into datetime | format date "%s"
    [
      "# HELP idr_etcd_certificate_expiry_seconds When the member's certificate expires, in seconds since the epoch."
      "# TYPE idr_etcd_certificate_expiry_seconds gauge"
      $"idr_etcd_certificate_expiry_seconds{member=\"($directory | path basename)\"} ($ends)"
      ""
    ] | str join "\n" | put $metrics "0644"
  }
}
