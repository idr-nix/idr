def main [runtime: path] {
  let source = $runtime | path join settings.json
  let data = open --raw $source | from json
  mut settings = $data.config
  if $data.smtpPassword? != null {
    let password = $data.smtpPassword | url encode --all
    $settings.global.smtp.connection_uri = ($settings.global.smtp.connection_uri | str replace "@" $":($password)@")
  }
  for entry in $data.registrations {
    # Ruma requires a URL key, including null for a passive bridge.
    {url: null} | merge $entry.registration | to json --raw | save --force $entry.path
  }
  $settings | to toml | save --force ($runtime | path join continuwuity.toml)
  rm $source
}
