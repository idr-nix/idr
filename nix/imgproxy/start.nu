def main [program: path, file: path] {
  let config = open --raw $file | from json
  mut settings = $config.environment
  if ($config.rotating | is-not-empty) {
    # Before the first rotation and after expiry the previous pair is current.
    let pairs = $config.rotating | uniq | each {|material| split-pair $material }
    $settings = $settings | upsert IMGPROXY_KEY (($settings.IMGPROXY_KEY? | default []) ++ $pairs.key)
    $settings = $settings | upsert IMGPROXY_SALT (($settings.IMGPROXY_SALT? | default []) ++ $pairs.salt)
  }

  # imgproxy silently disables signing with two empty values and prints
  # malformed hex keys in its error message.
  for field in [IMGPROXY_KEY IMGPROXY_SALT] {
    let values = $settings | get -o $field | default []
    if ($values | any {|value| $value !~ '^(?:[a-fA-F0-9]{2})+\z' }) {
      error make --unspanned {msg: $"Each ($field) credential must contain one nonempty hex string"}
    }
  }

  let values = $settings | items {|name, parts| [$name ($parts | str join ",")] } | into record
  with-env $values { exec $program }
}
