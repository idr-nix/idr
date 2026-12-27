# Automatic project maintenance can only update files this operator can decrypt.
# Keep explicit user commands strict; this helper is only for startup hooks.
export def decrypt-if-accessible [file: path, --output: path] {
  let output_args = if $output == null { [] } else { ["--output" $output] }
  let result = sops decrypt ...$output_args $file | complete
  if $result.exit_code == 128 {
    # SOPS CouldNotRetrieveKey: none of the available identities can recover
    # this file's data key. Parsing, ciphertext and MAC failures have other codes.
    return null
  }
  if $result.exit_code != 0 {
    error make {msg: $"Could not decrypt ($file): ($result.stderr | str trim)"}
  }
  $result.stdout
}

const editor = path self idr-sops-patch.nu

# Sets and drops values of a SOPS file, and sorts its keys with --sort.
# sops keeps the ciphertext of every other value, so that a deployment
# restarts only the services of the values that changed. False when none of
# the available identities can decrypt the file.
export def patch [file: path, set: record, --drop: list<string> = [], --sort] {
  # A trust bundle can exceed the size of an environment variable.
  # mktemp creates a private file even outside a rotation command.
  let request = ^mktemp --tmpdir idr-sops-patch.XXXXXXXXXX | str trim
  let result = try {
    {set: $set, drop: $drop, sort: $sort} | to json --raw | save --raw --force $request
    with-env {
      SOPS_EDITOR: ([$nu.current-exe --no-config-file --no-std-lib $editor] | str join " ")
      IDR_SOPS_PATCH: $request
    } { sops edit $file | complete }
  } finally {
    rm --force $request
  }
  # 200: the file has not changed.
  if $result.exit_code in [0 200] { return true }
  if $result.exit_code == 128 { return false }
  error make {msg: $"Could not change ($file): ($result.stderr | str trim)"}
}
