def credential [name: string] {
  open --raw ($env.CREDENTIALS_DIRECTORY | path join $name) | str trim --right --char "\n"
}

def main [server: path, port: int, key_groups: path, ...settings: string] {
  cluster

  for name in $settings {
    load-env { $name: (credential $"setting-($name)") }
  }

  let groups = open $key_groups
  if ($groups | is-not-empty) {
    # previousOf repeats the current key before the first rotation and
    # after expiry. Weaviate requires unique keys across all users.
    let pairs = $groups | enumerate | each {|group|
      0..<$group.item.count | each {|i| credential $"key-($group.index)-($i)" }
        | uniq | each {|key| {user: $group.item.user, key: $key} }
    } | flatten
    let keys = $pairs | get key
    # The server splits both lists on commas. A delimiter in a key would
    # give each fragment access under the same user in a one-user service.
    if ($keys | any {|key| $key == "" or $key =~ '[,\s]' }) {
      error make {msg: "Weaviate client API keys must be nonempty and contain no commas or whitespace."}
    }
    $env.AUTHENTICATION_APIKEY_USERS = $pairs | get user | str join ","
    $env.AUTHENTICATION_APIKEY_ALLOWED_KEYS = $keys | str join ","
  }

  exec $server --host :: --port $port --scheme http
}
