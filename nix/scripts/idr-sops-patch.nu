# The editor that `patch` of idr-sops.nu gives `sops edit`: it changes the
# decrypted file as IDR_SOPS_PATCH says. sops then keeps the ciphertext of
# every value that stays as it was.
def main [file: path] {
  let patch = open --raw $env.IDR_SOPS_PATCH | from json
  let yaml = ($file | str ends-with ".yaml") or ($file | str ends-with ".yml")
  let secrets = open --raw $file | if $yaml { from yaml } else { from json } | default {}
  let changed = $secrets | merge $patch.set | reject --optional ...$patch.drop
  let ordered = if $patch.sort and ($changed | is-not-empty) {
    $changed | transpose key value | sort-by key | transpose -rd
  } else {
    $changed
  }
  $ordered | if $yaml { to yaml } else { to json --raw } | save --force --raw $file
}
