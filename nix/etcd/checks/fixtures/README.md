These are public credentials for the etcd documentation tests. They must never
protect real data. The encrypted JSON includes synthetic WireGuard keys,
pairwise preshared keys, individual HTTPS certificates, and application passwords.
It uses the deliberately public age identity in `../../../testing/fixtures/runtime-secrets/key.txt`.
The public CA signs only these test certificates; they expire in 2126.
`updated.enc.json` changes only the application's password.

Each test member issues its own certificate for its endpoint name using the
authority in `authority.enc.json`. The replacement test switches the three
members to the authority in `authority-replaced.enc.json`. Both authority
certificates come from `idr-update-certs` and never expire.
