def main [input: path] {
  open $input | each {|entry|
    let attributes = $entry | reject dn | transpose name values
    let dn = $"dn:: ($entry.dn | encode base64)"
    [{name: dn, values: $entry.dn}] | append $attributes | each {|attribute|
      [$attribute.values] | flatten | each {|value|
        if $attribute.name == "userPassword" {
          $"userPassword: ($value)"
        } else if $attribute.name == "initialPasswordHash" {
          let hash = password-line $value
          let seed = ($dn + $hash) | hash sha256
          $"idrPasswordSeed: ($seed)\n($hash)\npwdReset: TRUE"
        } else {
          $"($attribute.name):: ($value | encode base64)"
        }
      } | str join "\n"
    } | where {|line| $line != ""} | str join "\n"
  } | str join "\n\n" | print
}
