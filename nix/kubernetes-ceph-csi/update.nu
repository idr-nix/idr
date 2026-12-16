def main [version?: string] {
    let version = $version | default { (http get https://api.github.com/repos/ceph/ceph-csi/releases/latest).tag_name | str replace -r '^v' '' }
    let directory = mktemp -d
    let charts = [rbd cephfs] | each {|driver|
        let file = $"($directory)/($driver).tgz"
        http get --raw $"https://ceph.github.io/csi-charts/($driver)/ceph-csi-($driver)-($version).tgz" | save $file
        let values = ^tar -xzOf $file $"ceph-csi-($driver)/values.yaml" | from yaml
        let images = [$values.nodeplugin $values.provisioner] | each {|component|
            $component | values | where {|v| ($v | describe -d).type == record and ($v.image? | is-not-empty)} | each {|v| $"($v.image.repository):($v.image.tag)" }
        } | flatten
        {driver: $driver, hash: (^nix hash file $file | str trim), images: $images}
    }
    let images = $charts.images | flatten | uniq | sort | each {|ref|
        let index = ^skopeo inspect --raw $"docker://($ref)" | from json
        let name = $ref | split row ':' | first
        let platforms = [amd64 arm64] | each {|arch|
            let digest = $index.manifests | where platform.os == linux and platform.architecture == $arch | first | get digest
            let file = $"($directory)/image.tar"
            ^skopeo --insecure-policy --override-os linux --override-arch $arch copy $"docker://($name)@($digest)" $"docker-archive:($file):($ref)" | ignore
            let hash = ^nix hash file $file | str trim
            rm $file
            {($arch): {imageDigest: $digest, hash: $hash}}
        } | into record
        {($ref): $platforms}
    } | into record
    rm -r $directory
    let source = ^nix store prefetch-file --json --unpack $"https://github.com/ceph/ceph-csi/archive/refs/tags/v($version).tar.gz" | from json | get hash
    {version: $version, source: $source, charts: ($charts | each {|c| {($c.driver): $c.hash}} | into record), images: $images} | to json --indent 2 | save -f nix/kubernetes-ceph-csi/release.json
}
