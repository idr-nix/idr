# Ceph's encoding of a key made from 16 or 32 random bytes in hexadecimal:
# its type, its date, which Ceph does not check, and its length and bytes.
let key = $env.KEY | str trim | decode hex
let header = match ($key | bytes length) {
  16 => {type: 0x[01 00], length: 0x[10 00]}
  32 => {type: 0x[02 00], length: 0x[20 00]}
  _ => { error make {msg: "Generate 16 or 32 random bytes in hexadecimal for a CephX key"} }
}
print --no-newline ([$header.type 0x[00 00 00 00 00 00 00 00] $header.length $key] | bytes collect | encode base64)
