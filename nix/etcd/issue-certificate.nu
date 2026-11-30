# Issues a member's certificate with the cluster's certificate authority, as
# root: before etcd starts, each day, and when the authority changes. etcd
# reads the served files again at each handshake, so nothing restarts.
#
# The state holds the authority that the member last issued with, and its key.
# When the configured authority is another one, the member signs the new
# authority's certificate with that key, which it then no longer has, and
# serves the result after its certificate: clients that still trust only the
# replaced authority accept the member through it. It keeps the last few such
# cross-certificates, each leading one authority further back.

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

def main [
  directory: string    # the member's directory
  authority: string    # the authority's certificate
  key: string          # the authority's key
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
  let crosses = $state | path join cross
  mkdir $directory $state $served $crosses
  ^chmod 0755 $directory
  ^chmod 0700 $state $crosses
  ^chgrp $group $served
  ^chmod 0750 $served
  # The key as of now, read once: a deployment may replace it meanwhile. A
  # run of a deployment that another has replaced may find the key of another
  # authority than its own: it changes nothing.
  let incoming = $state | path join ca.key.incoming
  open --raw $key | put $incoming "0600"
  if (^openssl x509 -in $authority -noout -pubkey | complete).stdout != (^openssl pkey -in $incoming -pubout | complete).stdout {
    rm --force $incoming
    error make {msg: "The certificate authority's key is not that of its certificate; a newer deployment issues with them."}
  }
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
    (^openssl x509 -in $authority -CA $held -CAkey $held_key -not_before $since -not_after 99991231235959Z -out $"($cross).new"
      | complete | must "sign the new authority with the replaced one" | ignore)
    ^mv -T $"($cross).new" $cross
    print "The certificate authority changed: clients of the replaced one are served through a cross-certificate."
  }
  # The certificate first: with only it replaced, the pair does not match,
  # and the next run signs nothing with it.
  open --raw $authority | put $held "0644"
  ^mv -T $incoming $held_key
  let kept = numbered $crosses
  $kept | skip $keep | each {|file| rm $file } | ignore

  let leaf = $state | path join leaf.pem
  let leaf_key = $state | path join leaf.key
  let leaf_names = $state | path join leaf.names
  # What the certificate is issued for: with other names or another validity,
  # it is issued again.
  let issued_for = $"($days) ($names | str join ',')"
  let usable = (
    ($leaf | path exists) and ($leaf_key | path exists) and ($leaf_names | path exists)
    and (open --raw $leaf_names | str trim) == $issued_for
    and (^openssl verify -CAfile $held $leaf | complete).exit_code == 0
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
    let until = (date now) + ($days * 1day) | date to-timezone UTC | format date "%Y%m%d%H%M%SZ"
    (^openssl x509 -req -in $request -CA $held -CAkey $held_key -not_before $from -not_after $until -extfile $extensions
      -out $"($leaf).new" | complete | must "issue the member's certificate" | ignore)
    ^mv -T $"($leaf_key).new" $leaf_key
    ^mv -T $"($leaf).new" $leaf
    $issued_for | save --force $leaf_names
    rm --force $request $extensions
  }

  let chain = [$leaf] ++ (numbered $crosses | first $keep)
  let served_key = $served | path join key.pem
  let before = if ($served_key | path exists) { open --raw $served_key } else { "" }
  if $before != (open --raw $leaf_key) {
    open --raw $leaf_key | put $served_key "0640"
  }
  # Each time: a run cut short may have left the key to root alone.
  ^chgrp $group $served_key
  ^chmod 0640 $served_key
  $chain | each {|file| open --raw $file } | str join | put ($served | path join cert.pem) "0644"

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
