These encrypted JSON files are public test fixtures, encrypted for the public
age identity in `nix/testing/fixtures/runtime-secrets`. They must never protect
real data.

They hold the authority `service-accounts` as `idr-update-certs` saves it for
`generate.ca` with `nextOf` and `retainFor = "368day"`: as made, after its
replacement, and after `idr-update-certs --force service-accounts`.
