# Upstream tests upgrades and rollbacks only between consecutive minor releases,
# and asks for the newest patch of the current minor before an upgrade.
def main [version?: string] {
    let path = 'nix/cilium/release.json'
    let release = open $path
    let current = $release.version | parse-version
    let version = $version | default { next-step $current }
    let target = $version | parse-version
    if $target.major != $current.major or ($target.minor - $current.minor | math abs) > 1 {
        error make {msg: $"Cilium ($version) is more than one minor release away from ($current.text)"}
    }
    let registry = 'https://quay.io/v2/cilium/cilium/manifests'
    let index = http get --raw --headers {Accept: application/vnd.oci.image.index.v1+json} $"($registry)/v($version)" | from json
    let images = [amd64 arm64] | each {|arch|
        let ref = $index.manifests | where platform.os == linux and platform.architecture == $arch | first
        let manifest = http get --raw --headers {Accept: application/vnd.oci.image.manifest.v1+json} $"($registry)/($ref.digest)"
        if $"sha256:($manifest | hash sha256)" != $ref.digest { error make {msg: $"Bad digest for ($arch)"} }
        {($arch): {digest: $ref.digest, layers: ($manifest | from json | get layers.digest)}}
    } | into record
    let base = 'https://api.github.com/repos/cilium/cilium/contents/pkg/k8s/apis/cilium.io/client/crds'
    let crds = http get $"($base)?ref=v($version)" | where type == dir | each {|dir|
        http get $dir.url | where name ends-with '.yaml' | each {|file|
            {name: $file.name, url: $file.download_url, sha256: (http get --raw $file.download_url | hash sha256)}
        }
    } | flatten | sort-by name
    if ($crds | is-empty) { error make {msg: 'No Cilium CRDs'} }
    # The operator has to match the agent. Render it here so that callers get
    # native objects without import from derivation.
    let operator = ^helm template cilium $"https://helm.cilium.io/cilium-($version).tgz" --namespace idr-addons --values nix/kubernetes-addons/values.yaml
        | from yaml
        | where {|o|
            $o.kind != DaemonSet and $o.metadata.name != cilium-tlsinterception-secrets and not ($o.kind == ServiceAccount and $o.metadata.name == cilium)
        }
    let image = lock-image ($operator | where kind == Deployment and metadata.name == cilium-operator | first).spec.template.spec.containers.0.image
    if $image.finalImageTag != $"v($version)" { error make {msg: $"Unexpected Cilium operator tag ($image.finalImageTag)"} }
    # The upgrade check starts the previous agent, also after refreshing the same release.
    let previous = if $version == $release.version { $release.previous } else { $release | select version images }
    {version: $version, images: $images, crds: $crds, operator: {image: $image, objects: $operator}, previous: $previous}
        | to json --indent 2 | save -f $"($path).new"
    mv -f $"($path).new" $path
}

def parse-version []: string -> record {
    let text = $in
    let parts = $text | parse -r '^(?<major>\d+)\.(?<minor>\d+)\.(?<patch>\d+)$'
    if ($parts | is-empty) { error make {msg: $"Not a Cilium release version: ($text)"} }
    $parts | first | into int major minor patch | insert text $text
}

def next-step [current: record]: nothing -> string {
    let releases = generate {|page|
        let batch = http get $"https://api.github.com/repos/cilium/cilium/releases?per_page=100&page=($page)"
        if ($batch | is-empty) { {} } else { {out: $batch, next: ($page + 1)} }
    } 1
    | flatten
    | where draft == false and prerelease == false and tag_name =~ '^v\d+\.\d+\.\d+$'
    | each { $in.tag_name | str substring 1.. | parse-version }
    | where major == $current.major
    let patches = $releases | where minor == $current.minor and patch > $current.patch
    let upgrades = $releases | where minor == ($current.minor + 1)
    [$patches $upgrades [$current]] | where { is-not-empty } | first | sort-by patch | last | get text
}
