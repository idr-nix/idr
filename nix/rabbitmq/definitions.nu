# The broker's definitions, from a template in which each secret is a marker
# `{"$idr-secret":"<input>"}`: the marker becomes the content of the
# generator's input of that name, as a JSON string, without a trailing newline.
def main [template: path, ...inputs: string] {
  $inputs | reduce --fold (open --raw $template) {|input, text|
    let value = $env | get $input | str replace --regex '\n$' '' | to json --raw
    $text | str replace --all $'{"$idr-secret":"($input)"}' $value
  }
}
