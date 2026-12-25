# The users' secret keys as one JSON object, by access key. Each argument is
# `<access key>=<input>`: the key's value is the content of the generator's
# input of that name, without a trailing newline.
def --wrapped main [...pairs: string] {
  $pairs | reduce --fold {} {|pair, keys|
    let parts = $pair | split row --number 2 "="
    $keys | insert $parts.0 ($env | get $parts.1 | str replace --regex '\n$' '')
  } | to json --raw
}
