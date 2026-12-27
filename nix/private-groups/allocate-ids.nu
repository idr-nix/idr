# Gives private accounts their IDs before the NixOS users activation script
# runs. That script revives a saved GID before searching its system pool, so
# seed only new groups and leave removal and revival to it.
const uid_map = "/var/lib/nixos/uid-map"
const gid_map = "/var/lib/nixos/gid-map"

def saved-ids [file: path] {
    if ($file | path exists) { open --raw $file | from json } else { {} }
}

def entries [file: path] {
    if ($file | path exists) { open --raw $file | lines } else { [] }
}

def local-ids [lines: list<string>] {
    if ($lines | is-empty) { return {} }
    $lines | split column : name password id | select name id | update id { into int }
        | transpose --as-record --header-row
}

# An interruption leaves the earlier file.
def replace [file: path] {
    let content = $in
    let tmp = mktemp -p ($file | path dirname) $".($file | path basename).XXXXXXXX"
    if ($file | path exists) { ^cp --preserve=mode,ownership $file $tmp }
    $content | save -f $tmp
    mv -f $tmp $file
}

def check-reservations [kind: string, names: list<string>, known: record, reserved: list<int>] {
    for name in $names {
        let id = $known | get -o $name
        if $id in $reserved {
            error make {msg: $"The ($kind) of ($name) \(($id)\) is assigned explicitly to another account"}
        }
    }
}

def allocate [range: record, database: string, names: list<string>, saved: record, local: record, reserved: list<int>] {
    if ($names | is-empty) { return {} }
    let nss = ^timeout -k 2s 10s getent $database | complete
    if $nss.exit_code != 0 { error make {msg: $"Cannot read ($database)"} }
    let ids = $nss.stdout | lines | split column : name password id | get -o id | default [] | into int
    let used = $saved | values | append ($local | values) | append $reserved | append $ids
    let available = $range.to..$range.from | where {|id| $id not-in $used } | first ($names | length)
    if ($available | length) < ($names | length) {
        let kind = if $database == "passwd" { "user" } else { "group" }
        error make {msg: $"IDR private ($kind) range ($range.from)–($range.to) exhausted"}
    }
    $names | zip $available | into record
}

# NixOS revives saved GIDs anywhere but system UIDs only in 400–999.
# These are just the missing accounts whose UID it would not restore.
def missing-accounts [spec: record, gids: record] {
    let users = $spec.users.accounts
    if ($users | is-empty) { return [] }
    let saved = saved-ids $uid_map
    let local = local-ids (entries /etc/passwd)
    check-reservations UID ($users | get name) ($saved | merge $local) $spec.users.reserved
    let missing = $users | where {|user|
        $user.name not-in $local and ($user.name not-in $saved or ($saved | get $user.name) not-in 400..999)
    }
    let new = $missing | where {|user| $user.name not-in $saved } | each {|user| $user.name }
    let uids = $saved | merge (allocate $spec.range passwd $new $saved $local $spec.users.reserved)
    $missing | each {|user|
        let uid = $uids | get $user.name
        let gid = $user.gid | default { $gids | get $user.group }
        if $uid in ($local | values) {
            error make {msg: $"Cannot restore ($user.name): UID ($uid) is already assigned"}
        }
        {name: $user.name, group: $user.group, uid: $uid, gid: $gid}
    }
}

def create-accounts [sysusers: path, users: list<record>] {
    let rules = $users | each {|user|
        [$"g ($user.group) ($user.gid)" $"u ($user.name) ($user.uid):($user.group)"]
    } | flatten
    let shadow = if ("/etc/shadow" | path exists) { open --raw /etc/shadow } else { "" }
    ^$sysusers --inline ...$rules
    # With mutable users, NixOS sets a declared password only for a user without
    # an entry, and sysusers has added a locked one.
    $shadow | replace /etc/shadow
    # sysusers may substitute another ID if a requested ID is taken.
    let uids = local-ids (entries /etc/passwd)
    let gids = local-ids (entries /etc/group)
    for user in $users {
        if ($uids | get $user.name) != $user.uid or ($gids | get $user.group) != $user.gid {
            error make {msg: $"Unexpected IDs for ($user.name) and ($user.group)"}
        }
    }
}

def renumber-groups [lines: list<string>, gids: record] {
    $lines | each {|line|
        let fields = $line | split row :
        let gid = $gids | get -o $fields.0
        if $gid == null { $line } else { $fields | update 2 ($gid | into string) | str join : }
    } | str join (char nl) | $in + (char nl) | replace /etc/group
}

def main [manifest: path, --check] {
    let spec = open $manifest
    let saved = saved-ids $gid_map
    let lines = entries /etc/group
    let local = local-ids $lines
    let known = $saved | merge $local
    check-reservations GID $spec.groups.names $known $spec.groups.reserved
    let new = $spec.groups.names | where {|name| $name not-in $known }

    # Stage 2 records /run/booted-system after activation. Never change
    # a running process's group. Preflight includes the next boot's needs.
    let boot = $env.NIXOS_ACTION? == null and not ("/run/booted-system" | path exists)
    let moving = if $check or $boot {
        $spec.groups.migrate | where {|name|
            let gid = $saved | get -o $name
            $gid in 400..999 and ($known | get -o $name) == $gid
        }
    } else { [] }
    let additions = allocate $spec.range group ($new | append $moving) $saved $local $spec.groups.reserved
    let users = missing-accounts $spec ($known | merge $additions)
    if $check or $env.NIXOS_ACTION? == "dry-activate" { return }

    # On a persistent root NixOS prefers /etc/group to the map. Write it
    # first so an interrupted migration still has both GIDs reserved.
    if ($moving | any {|name| $name in $local }) { renumber-groups $lines $additions }
    if ($additions | is-not-empty) {
        mkdir /var/lib/nixos
        $saved | merge $additions | to json --raw | replace $gid_map
    }
    if ($users | is-not-empty) { create-accounts $spec.sysusers $users }
}
