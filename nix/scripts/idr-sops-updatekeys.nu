use idr-common.nu [save-atomic]

def has-sops-metadata [file: path] {
  # Machine setup writes plaintext placeholders before its first encryption.
  # Parse the document instead of using `sops filestatus`, which also reports
  # false for damaged metadata (for example a missing MAC or version).
  let document = if ($file | str ends-with ".enc.bin") {
    open --raw $file | from json
  } else {
    open $file
  }
  let documents = if ($document | describe | str starts-with "record") {
    [$document]
  } else if ($document | describe) =~ '^(list|table)' {
    $document
  } else {
    []
  }
  $documents | any {|document|
    ($document | describe | str starts-with "record") and ("sops" in $document)
  }
}

# What `sops updatekeys` made of a file: `current` when its recipients
# already are those of .sops.yaml, which takes no identity, `updated` when
# it changed them, and `inaccessible` when none of the available identities
# can recover the file's data key.
def sync [file: path] {
  let before = open --raw $file | hash sha256
  let result = sops updatekeys -y $file | complete
  # SOPS CouldNotRetrieveKey. Parsing and configuration failures have other codes.
  if $result.exit_code == 128 {
    return "inaccessible"
  }
  if $result.exit_code != 0 {
    error make {msg: $"Could not update the recipients of ($file): ($result.stderr | str trim)"}
  }
  if (open --raw $file | hash sha256) == $before { "current" } else { "updated" }
}

def main [--pending] {
  if not ($env.PRJ_ROOT | path exists) or (ls --directory --long $env.PRJ_ROOT | first | get readonly) {
    return
  }
  cd $env.PRJ_ROOT

  let pending_files_path = $env.PRJ_DATA_DIR | path join "pending-sops-updatekeys.json"
  let files = if $pending {
    if ($pending_files_path | path exists) {open $pending_files_path} else {[]}
  } else {
    fd --hidden --exclude .git -t f -e enc.json -e enc.bin -e enc.yaml --print0 --strip-cwd-prefix
      | split row (char nul)
      | where $it != ""
  } | where ($it | path exists)
    | where {|file| has-sops-metadata $file}

  if ($files | is-empty) {
    rm --force $pending_files_path
    return
  }
  $files | to json | save-atomic $pending_files_path

  # Most files are current. Leave the key command out until a file needs it.
  let keyless = $files | par-each --keep-order {|file|
    hide-env --ignore-errors SOPS_AGE_KEY_CMD
    {file: $file, state: (sync $file)}
  }

  # The key command can ask the operator, as for a passphrase. Files are
  # synced one at a time until it has opened one, so that it asks once: an
  # agent that keeps the answer serves the files that follow in parallel.
  mut keyed = []
  mut waiting = $keyless | where state == "inaccessible" | get file
  while ($waiting | is-not-empty) {
    let file = $waiting | first
    $waiting = $waiting | skip 1
    let state = sync $file
    $keyed = $keyed | append {file: $file, state: $state}
    if $state != "inaccessible" {
      break
    }
  }
  let parallel = $waiting | par-each {|file| {file: $file, state: (sync $file)} }
  let synced = ($keyless | where state != "inaccessible") ++ $keyed ++ $parallel

  $synced | where state == "updated" | get file | sort | each {|file| print $"Updated the recipients of ($file)" } | ignore
  let remaining = $synced | where state == "inaccessible" | get file
  $files | where $it not-in $remaining | each {|file|
    git add $file
  } | ignore

  if ($remaining | is-empty) {
    rm --force $pending_files_path
  } else {
    $remaining | to json | save-atomic $pending_files_path
  }
}
