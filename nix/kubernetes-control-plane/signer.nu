# A PEM certificate can be wrapped at different columns in two bundles.
def bodies [pem: string] {
  $pem | parse --regex '(?s)-----BEGIN CERTIFICATE-----(?<body>.*?)-----END CERTIFICATE-----' | each {|entry|
    $entry.body | str replace --all --regex '\s' ""
  }
}

def main [action: string, file: path, out?: path] {
  let settings = open $file
  if $action == "check" {
    let requested = $settings.signers | items {|kind, path|
      let signer = bodies (open --raw $path)
      let deployed = bodies (open --raw ($settings.bundles | get $kind))
      if ($signer | length) != 1 or $signer.0 not-in $deployed {
        error make {msg: $"The ($kind) signer of ($settings.unit) must be in its API server's nodeAuthorities.($kind)."}
      }
      {kind: $kind, body: $signer.0}
    }
    $settings | reject bundles | update signers $requested | to json | save --raw $out
    return
  }

  let current = try { open $settings.state }
  let allowed = $current.version? == 1 and ($settings.signers | all {|signer|
    let list = $current.state.followed.authorities | get $signer.kind
    $signer.body in (bodies ($list | str join "\n"))
  })
  if $action == "condition" {
    if not $allowed { exit 1 }
    return
  }

  let metrics = $settings.directory | path join metrics.prom
  let held = $settings.directory | path join held
  if not $allowed {
    "1" | save --raw --force $held
    ^systemctl --no-block stop $settings.unit
  } else if ($held | path exists) {
    ^systemctl --no-block start $settings.unit
    rm $held
  }
  $"idr_kubernetes_signer_held ((not $allowed) | into int)\n" | save --raw --force $"($metrics).new"
  mv --force $"($metrics).new" $metrics
}
