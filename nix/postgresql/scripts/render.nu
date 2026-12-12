# Prints a template with the text of each secret in place of its marker,
# `@@<variable>@@`, the secrets being in the environment: in JSON as a
# string, in pgBackRest's INI format as the rest of a line.
def main [format: string, template: path] {
  let secrets = $env | columns | where ($it | str starts-with "IDR_SECRET_")
  $secrets | reduce --fold (open --raw $template) {|variable, text|
    let value = $env | get $variable | str replace --regex '\n+$' ''
    if $format == "json" {
      $text | str replace --all $'"@@($variable)@@"' ($value | to json --raw)
    } else {
      if ($value =~ '[\r\n]') {
        error make {msg: $"A secret of pgbackrest.settings, ($variable), spans lines, which pgbackrest.conf cannot hold."}
      }
      $text | str replace --all $"@@($variable)@@" $value
    }
  }
}
