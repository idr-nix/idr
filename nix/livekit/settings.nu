def main [file: path, --address, --clients] {
  mut settings = open --raw $file | from json
  if $address {
    $settings = ($settings | upsert rtc.node_ip (node-address))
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
