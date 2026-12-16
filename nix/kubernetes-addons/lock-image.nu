def lock-image [reference: string]: nothing -> record {
  let ref = $reference | split row '@'
  let image = $ref.0 | split row ':'
  let digest = $ref.1? | default { $"sha256:(^skopeo inspect --raw $'docker://($ref.0)' | hash sha256)" }
  let hashes = [amd64 arm64] | each {|arch|
    let lock = ^nix-prefetch-docker --json --quiet --arch $arch --final-image-tag $image.1 $image.0 $digest | from json
    {($arch): $lock.hash}
  } | into record
  {imageName: $image.0, finalImageTag: $image.1, imageDigest: $digest, hashes: $hashes}
}
