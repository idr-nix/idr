def descriptor [digest: string] {
  open --raw (layout-path $digest) | from json
}

def layout-path [digest: string] {
  if $digest !~ '^sha256:[0-9a-f]{64}$' { error make {msg: $"Invalid OCI digest ($digest)"} }
  "layout/blobs/sha256" | path join ($digest | str substring 7..)
}

# Skopeo labels the plain layers of a Docker archive as gzip.
def label-plain-layers [] {
  let index = open layout/index.json
  let old = $index.manifests.0.digest
  let manifest = descriptor $old
  let layers = $manifest.layers | each {|layer| $layer | update mediaType "application/vnd.oci.image.layer.v1.tar" }
  let text = $manifest | update layers $layers | to json -r
  let digest = $"sha256:($text | hash sha256)"
  rm (layout-path $old)
  $text | save (layout-path $digest)
  $index | update manifests.0.digest $digest | update manifests.0.size ($text | str length) | to json -r | save -f layout/index.json
}

def main [] {
  let ref = $env.reference
  let closure = $env.closure? | default ""
  if $closure != "" {
    mkdir layout
    ^tar -xf $env.archive -C layout blobs index.json oci-layout
  } else {
    let files = ^tar -tf $env.archive | lines
    let format = if ("oci-layout" in $files) or ("./oci-layout" in $files) { "oci-archive" } else { "docker-archive" }
    # Both transports are local. The derivation producing the input authenticates it.
    # Compressing here would tie the manifest digest to skopeo's version.
    ^skopeo --insecure-policy --tmpdir $env.TMPDIR --override-os linux --override-arch $env.arch copy --dest-oci-accept-uncompressed-layers $"($format):($env.archive)" oci:layout
    if $format == "docker-archive" { label-plain-layers }
  }
  let index = open layout/index.json
  let target = $index.manifests | first
  let manifest = descriptor $target.digest
  let config = descriptor $manifest.config.digest
  if $config.os != "linux" or $config.architecture != $env.arch {
    error make {msg: $"($ref) is for ($config.os)/($config.architecture), expected linux/($env.arch)"}
  }
  if ($ref | str contains "@") and ($ref | split row @ | last) != $target.digest {
    error make {msg: $"($ref) does not name the imported manifest ($target.digest)"}
  }
  for layer in $manifest.layers {
    let nix = $layer.annotations? | default {} | columns | where {|key| $key | str starts-with "containerd.io/snapshot/nix-" }
    if $closure != "" and ($layer.annotations."containerd.io/snapshot/nix-closure"? != $closure or ($nix | length) != 1) {
      error make {msg: $"Unexpected closure annotation for ($ref)"}
    }
    if not (layout-path $layer.digest | path exists) or ($closure == "" and ($nix | is-not-empty)) {
      error make {msg: $"($ref) needs a self-contained image layer for ($layer.digest)"}
    }
  }

  # containerd honors io.containerd.image.name even in preference to --base-name.
  # Publish under the requested name only after unpack.
  let key = $"($ref)@($target.digest)" | hash sha256
  let stage = $"idr.invalid/import/($key)@($target.digest)"
  let entry = $target | upsert annotations {"io.containerd.image.name": $stage}
  $index | update manifests [$entry] | to json -r | save -f layout/index.json
  mkdir $env.out
  {digest: $target.digest, id: $manifest.config.digest, key: $key, stage: $stage, closure: $closure} | to json -r | save ($env.out | path join image.json)
  ^tar --sort=name --owner=0 --group=0 --mtime=@1 -cf ($env.out | path join image.tar) -C layout oci-layout index.json blobs
}
