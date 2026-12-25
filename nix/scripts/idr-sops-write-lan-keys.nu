use idr-sops.nu [patch]

# The identity with which a machine proves itself on its local network
# (idr.connectivity.lan): the private key in PEM, the public key in base64.
export def lan-discovery-key [] {
  let private = ^openssl genpkey -algorithm ed25519
  # The key itself follows 12 bytes that name the algorithm.
  let public = $private | ^openssl pkey -pubout -outform DER | into binary | bytes at 12.. | encode base64
  {
    lan_discovery_ed25519_key: $private
    lan_discovery_ed25519_key_pub_unencrypted: $public
  }
}

# Adds the key to the secrets files of machines that advertise themselves and
# have none.
def main [...files: string] {
  if not ($env.PRJ_ROOT | path exists) or (ls --directory --long $env.PRJ_ROOT | first | get readonly) {
    return
  }
  cd $env.PRJ_ROOT
  for file in $files {
    let secrets = open $file
    if "sops" not-in $secrets or "lan_discovery_ed25519_key" in $secrets { continue }
    if (patch $file (lan-discovery-key) --sort) {
      print $"Added a LAN discovery key to ($file)."
    } else {
      print $"($file) needs a LAN discovery key: enter this shell as an operator who can decrypt it."
    }
  }
}
