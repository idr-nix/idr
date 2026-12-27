# Prepare encrypted SOPS files in a private directory. Validate all
# candidates before replacing any file of the working tree.
use idr-sops.nu [patch]

export def selected-rule [policy: record, filename: string] {
  $policy.creation_rules
    | where {|rule| $filename =~ ($rule.path_regex? | default "") }
    | first
}

export def file-policy [policy: record, rule: record, directory: path] {
  mkdir $directory
  let config = $directory | path join ".sops.yaml"
  $policy
    | update creation_rules [($rule | upsert path_regex '^secrets\.enc\.(json|yaml|bin)$')]
    | to yaml
    | save $config
  $config
}

# Keep material and provider diagnostics out of errors, including the output
# from a provider that returned a credential and then failed.
export def checked [what: string] {
  let result = $in
  if $result.exit_code != 0 { error make {msg: $"($what) failed with status ($result.exit_code)"} }
  $result.stdout
}

export def decode [file: string] {
  let data = $in
  if ($file | str ends-with ".json") { $data | from json } else { $data | from yaml }
}

export def current [file: string] {
  let path = $file | path expand --no-symlink
  $path | path relative-to $env.PRJ_ROOT | ignore
  # Git does not carry empty directories. Check the existing ancestor
  # before creating a new subtree, and check again before publication.
  mut ancestor = $path | path dirname
  while ($ancestor | path type) == null { $ancestor = $ancestor | path dirname }
  if ($ancestor | path expand --strict) != $ancestor or ($file | path type) not-in [null "file"] {
    error make {msg: $"Expected a regular SOPS file in the project: ($file)"}
  }
  if ($file | path exists) { open --raw $file } else { null }
}

export def check-missing [file: string, original: any, missing: list] {
  if ($missing | is-not-empty) {
    for ref in ["HEAD" ""] {
      let version = git show $"($ref):($file)" | complete
      if $version.exit_code == 0 {
        let past = $version.stdout | decode $file
        if $original == null or ($missing | any {|k| $k in $past }) {
          error make {msg: $"Missing previously tracked secrets in ($file). Restore the encrypted material."}
        }
      }
    }
  }
}

export def decrypt [file: string, initialize: bool] {
  let result = ^sops decrypt --output-type json $file | complete
  if $initialize and $result.exit_code == 128 {
    print --stderr $"Cannot initialize ($file) with this SOPS identity."
    return null
  }
  $result | checked $"Decrypting ($file)" | from json
}

# Check recipients before issuance. Keep the existing data key and
# unrelated ciphertext unless recipients change or we reset the key.
export def stage [
  file: string, directory: path, policy: record, force: bool, initialize: bool, privateFields: list
  --baseline: record # Original bytes and decrypted values checked while planning.
] {
  let original = $baseline.original
  let config = file-policy $policy (selected-rule $policy $file) $directory
  let path = $directory | path join $"secrets.enc.($file | path parse | get extension)"
  let missing = $privateFields | where {|name| $name not-in $baseline.data }
  let probe = $missing | reduce --fold {} {|name, fields| $fields | insert $name "pending" }
  if $original == null {
    mkdir ($file | path dirname)
    $probe | to json --raw | ^sops --config $config encrypt --input-type json --filename-override $path
      | complete | checked $"Checking encryption policy for ($file)" | save --raw $path
  } else {
    $original | save --raw $path
    ^sops --config $config updatekeys --yes $path | complete | checked $"Checking recipients of ($file)" | ignore
    if $force or (open --raw $path) != $original {
      ^sops rotate --in-place $path | complete | checked $"Rotating the data key of ($file)" | ignore
    }
    # The file may predate the current creation rule. Exercise its actual
    # encryption selector on any new fields before contacting a provider.
    if ($missing | is-not-empty) and not (patch $path $probe) {
      error make {msg: $"Cannot check new fields of ($file)"}
    }
  }
  let check = decrypt $path $initialize
  if $check == null { return null }
  let encrypted = open $path
  for name in $privateFields {
    if not ($encrypted | get $name | str starts-with "ENC[AES256_GCM,") {
      error make {msg: $"The SOPS policy must encrypt ($file)#($name)"}
    }
  }
  if $check != ($baseline.data | merge $probe) {
    error make {msg: $"The staged credentials differ from ($file)"}
  }
  {file: $file, original: $original, data: $baseline.data, directory: $directory, path: $path}
}

export def publish-candidate [plan: record, updates: record, drop: list] {
  let data = $plan.data
  let file = $plan.file
  let path = $plan.path
  let ok = try { patch $path $updates --drop $drop --sort } catch { false }
  if not $ok { error make {msg: $"Cannot update ($file)"} }
  let encrypted = open $path
  for k in ($updates | columns) {
    let ok = if ($k | str ends-with "_unencrypted") {
      ($encrypted | get $k) == ($updates | get $k)
    } else {
      $encrypted | get $k | str starts-with "ENC[AES256_GCM,"
    }
    if not $ok { error make {msg: $"Wrong SOPS encryption policy for ($file)#($k)"} }
  }
  let verified = ^sops decrypt --output-type json $path | complete | checked $"Verifying ($file)" | from json
  if $verified != ($data | merge $updates | reject --optional ...$drop) {
    error make {msg: $"Verification failed for ($file)"}
  }
  {file: $file, original: $plan.original, candidate: $path}
}
