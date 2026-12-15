# The NixOS users activation script revives a saved GID before searching
# its system pool. Seed only new names, leaving removal and revival to it.
def main [manifest: path] {
    let spec = open $manifest
    let file = "/var/lib/nixos/gid-map"
    let saved = if ($file | path exists) { open --raw $file | from json } else { {} }
    let local = if ("/etc/group" | path exists) {
        open --raw /etc/group | lines | split column : name password gid members
        | select name gid | update gid { into int } | transpose --as-record --header-row
    } else { {} }
    let known = $saved | merge $local
    let names = $spec.names | where {|name| $name not-in $known }
    if ($names | is-empty) { return }

    let nss = getent group | complete
    if $nss.exit_code != 0 { error make {msg: "Cannot read system groups"} }
    let gids = $nss.stdout | lines | split column : name password gid members | get -o gid | default [] | into int
    let used = $saved | values | append ($local | values) | append $spec.reserved | append $gids
    let available = $spec.to..$spec.from | where {|gid| $gid not-in $used } | first ($names | length)
    if ($available | length) < ($names | length) {
        error make {msg: $"IDR secret group range ($spec.from)–($spec.to) exhausted"}
    }
    let additions = $names | zip $available | into record
    if $env.NIXOS_ACTION? == "dry-activate" { return }
    mkdir /var/lib/nixos
    let tmp = mktemp -p /var/lib/nixos .gid-map.XXXXXXXX
    $saved | merge $additions | to json --raw | save -f $tmp
    mv -f $tmp $file
}
