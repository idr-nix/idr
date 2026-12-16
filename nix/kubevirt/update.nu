# KubeVirt updates from one minor release to the next only. Without a
# requested version, this takes the latest release that does not skip one.
def main [requested?: string] {
    let current = open nix/kubevirt/release.json | get version | parse-release
    let version = $requested | default {
        http get "https://api.github.com/repos/kubevirt/kubevirt/releases?per_page=100"
        | where {|r| not $r.draft and not $r.prerelease }
        | get tag_name
        | str replace -r '^v' ''
        | where {|v| $v =~ '^\d+\.\d+\.\d+$' }
        | each {|v| $v | parse-release }
        | where major == $current.major and minor <= $current.minor + 1
        | sort-by major minor patch
        | last
        | get version
    } | str replace -r '^v' ''
    let next = $version | parse-release
    if $next.major == $current.major and $next.minor > $current.minor + 1 {
        error make {msg: $"KubeVirt ($version) skips a minor release after ($current.version)"}
    }
    let release = $"https://github.com/kubevirt/kubevirt/releases/download/v($version)"
    let operator = http get --raw $"($release)/kubevirt-operator.yaml" | hash sha256
    let source = $"https://raw.githubusercontent.com/kubevirt/kubevirt/v($version)/pkg/virt-operator/resource/generate/components/data/virt-template"
    let templates = http get --raw $"($source)/install-virt-operator.yaml" | lines | parse -r 'image: quay.io/kubevirt/(?<name>virt-template-[^:]+):(?<tag>\S+)'
    if ($templates | length) != 2 { error make {msg: "Review upstream template images"} }
    let components = [api controller exportproxy exportserver handler launcher operator] | each {|name|
        {name: $"virt-($name)", tag: $"v($version)"}
    }
    let images = $components | append $templates | each {|component|
        let url = $"https://quay.io/v2/kubevirt/($component.name)/manifests"
        let index = http get --raw --headers {Accept: application/vnd.oci.image.index.v1+json} $"($url)/($component.tag)" | from json
        let platforms = [amd64 arm64] | each {|arch|
            let ref = $index.manifests | where platform.os == linux and platform.architecture == $arch | first
            let raw = http get --raw --headers {Accept: application/vnd.oci.image.manifest.v1+json} $"($url)/($ref.digest)"
            if $"sha256:($raw | hash sha256)" != $ref.digest { error make {msg: $"Bad digest for ($component.name)/($arch)"} }
            let manifest = $raw | from json
            let blobs = [$manifest.config.digest] | append $manifest.layers.digest | uniq
            {($arch): {digest: $ref.digest, size: $ref.size, blobs: $blobs}}
        } | into record
        {($component.name): ({tag: $component.tag} | merge $platforms)}
    } | into record
    {version: $version, operator: $operator, images: $images} | to json --indent 2 | save -f nix/kubevirt/release.json
}

def parse-release []: string -> record {
    let version = $in
    let parts = $version | split row '.' | into int
    {version: $version, major: $parts.0, minor: $parts.1, patch: $parts.2}
}
