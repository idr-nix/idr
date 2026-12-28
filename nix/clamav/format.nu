def format-option [name: string]: any -> string {
  let value = $in
  let text = match ($value | describe) {
    "bool" => (if $value { "yes" } else { "no" })
    _ => ($value | into string)
  }
  # The value may be a secret, so the error names only the option.
  if ($text | is-empty) or ($text =~ '[\r\n\x00]') {
    error make --unspanned {msg: $"The value of ($name) must be a single line that is not empty"}
  }
  $"($name) ($text)\n"
}

def format-settings [settings: path]: nothing -> string {
  open --raw $settings
  | from json
  | items {|name, value| [$value] | flatten | each {|item| $item | format-option $name } }
  | flatten
  | str join
}

def main [] {}

def "main render" [settings: path, output: path] {
  format-settings $settings | save --force $output
  rm --permanent $settings
}

def "main check" [clamconf: path, settings: path, file: string] {
  let directory = mktemp --directory
  format-settings $settings | save ($directory | path join $file)
  let result = ^$clamconf $"--config-dir=($directory)" | complete
  let output = $"($result.stdout)\n($result.stderr)"
  # clamconf can exit successfully after a parse error.
  if $result.exit_code != 0 or ($output =~ '(?m)^ERROR:') {
    print --stderr $output
    exit 1
  }
}
