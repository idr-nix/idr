def main [template: path, ...secrets: string] {
  mkdir conf extensions/plugins extensions/downloads extensions/jdbc-driver/oracle
  let extra = $secrets | each {|key|
    let credential = $env.CREDENTIALS_DIRECTORY | path join $"setting-($key)"
    let value = if $key == "sonar.secretKeyPath" {
      $credential
    } else {
      open --raw $credential | decode utf-8 | str replace --regex '[\r\n]+$' ''
    }
    # Sonar loads UTF-8 with java.util.Properties.load(Reader).
    let escaped = $value
      | str replace --all '\' '\\'
      | str replace --all "\n" '\n'
      | str replace --all "\r" '\r'
      | str replace --all "\t" '\t'
      | str replace --all " " '\ '
    $"($key)=($escaped)"
  }
  [(open --raw $template) ...$extra] | str join "\n" | save --force conf/sonar.properties
}
