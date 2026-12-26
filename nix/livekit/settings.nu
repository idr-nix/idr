def main [file: path, --ip: path, --clients] {
  mut settings = open --raw $file | from json
  if $ip != null {
    $settings = ($settings | upsert rtc.node_ip (own-address $ip))
  }
  if $clients {
    let credentials = open --raw ($env.CREDENTIALS_DIRECTORY | path join livekit-keys) | from json
    let keys = $settings.keys? | default {}
    if ($credentials | columns | any {|key| $key in ($keys | columns)}) {
      error make --unspanned {msg: "A LiveKit client API key is also in settings.keys."}
    }
    $settings = ($settings | upsert keys ($keys | merge $credentials))
  }
  $settings | to json --raw | save --force $file
}
