These encrypted JSON files and their test CA are public test fixtures, encrypted
for the public age identity in `nix/devshell/checks/fixtures/runtime-secrets`.
They hold certificates as `idr-update-certs` saves them, for test domains only.

`recipients-project` is a project tree for evaluating SOPS recipient rules: its
files hold no secrets, and `gateway-host.json` gives the public key of a machine
of another project.
