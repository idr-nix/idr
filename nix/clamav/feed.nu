# Installs the seed and the declared databases beside those of freshclam.

def digest [file: path] {
  open --raw $file | hash sha256
}

# CVD and CLD files start with a text header, ClamAV-VDB:<time>:<version>:...
def cvd-version [file: path] {
  open --raw $file | first 512 | decode utf-8 | split row ":" | get 2 | into int
}

# An unreadable database counts as missing, so that the seed repairs it.
def installed-version [files: list] {
  $files
  | where {|file| $file | path exists }
  | each {|file| try { cvd-version $file } catch { 0 } }
  | append 0
  | math max
}

# The installer or FreshClam can stop after publishing one format but before
# removing the other. FreshClam prefers CLD on a mirror and CVD locally.
def stale-database [directory: path, name: string] {
  let db = $name | path parse
  if $db.extension not-in [cld cvd] { return false }
  let extension = if $db.extension == "cld" { "cvd" } else { "cld" }
  let other = $"($directory)/($db.stem).($extension)"
  ($other | path exists) and (cvd-version $other) > (cvd-version $"($directory)/($name)")
}

def is-signature-of [stem: string, name: string] {
  ($name | str starts-with $"($stem)-") and ($name | str ends-with ".sign")
}

def names-in [directory: path] {
  ls $directory | each {|file| $file.name | path basename }
}

def write-manifest [manifest: path, files: list] {
  {version: 1, files: $files} | to json | save --force $"($manifest).new"
  mv --force $"($manifest).new" $manifest
}

def cvds-in [seed: path] {
  let databases = names-in $seed | where {|name| $name | str ends-with ".cvd" }
  if ($databases | is-empty) {
    error make --unspanned {msg: $"The seed ($seed) holds no .cvd file"}
  }
  $databases
}

# Runs at build time, where a path outside the Nix store is missing.
def "main check" [plan_file: path] {
  let plan = open $plan_file
  if $plan.seed != null and ($plan.seed | path exists) {
    cvds-in $plan.seed | ignore
  }
  let readable = $plan.databases
    | columns
    | where {|name| $plan.databases | get $name | path exists }
  # Each on its own, as ClamAV silently skips an unknown type beside others.
  for name in ($readable | where {|name| not ($name | str ends-with ".sign") }) {
    let stem = $name | path parse | get stem
    let directory = mktemp --directory
    for file in ($readable | where {|file| ($file == $name) or (is-signature-of $stem $file) }) {
      cp ($plan.databases | get $file) $"($directory)/($file)"
    }
    let result = ^($plan.clamscan) $"--database=($directory)" --no-summary $plan.empty | complete
    if $result.exit_code != 0 {
      error make --unspanned {msg: $"ClamAV cannot load the database ($name):\n($result.stderr)"}
    }
  }
}

def main [plan_file: path] {
  let plan = open $plan_file
  let stage = $"($plan.state)/stage"
  # Names the declared files, to remove them once they are withdrawn.
  let manifest = $"($plan.state)/databases.json"
  mkdir $plan.directory
  rm --recursive --force $stage
  mkdir $stage

  let previous = if ($manifest | path exists) {
    let recorded = open $manifest
    if $recorded.version != 1 {
      error make {msg: $"($manifest) has the unknown version ($recorded.version)"}
    }
    $recorded.files
  } else {
    []
  }
  let declared = $plan.databases | columns
  let withdrawn = $previous | where {|name| $name not-in $declared }

  let seeds = if $plan.seed == null { [] } else { names-in $plan.seed }
  let seed_databases = if $plan.seed == null { [] } else { cvds-in $plan.seed }

  # Stems of the seed's databases that are newer than the installed ones.
  let refreshed = $seed_databases
    | where {|name| $name not-in $declared }
    | where {|name|
      let stem = $name | path parse | get stem
      let installed = [$"($stem).cvd" $"($stem).cld"]
        | where {|file| $file not-in $withdrawn }
        | each {|file| $"($plan.directory)/($file)" }
      (cvd-version $"($plan.seed)/($name)") > (installed-version $installed)
    }
    | each {|name| $name | path parse | get stem }

  for stem in $refreshed {
    let files = $seeds | where {|name| ($name == $"($stem).cvd") or (is-signature-of $stem $name) }
    for name in $files {
      cp $"($plan.seed)/($name)" $"($stage)/($name)"
    }
  }
  for name in $declared {
    let source = $plan.databases | get $name
    let target = $"($plan.directory)/($name)"
    if (not ($target | path exists)) or ((digest $target) != (digest $source)) {
      cp $source $"($stage)/($name)"
    }
  }

  let staged = names-in $stage
  let obsolete = names-in $plan.directory
    | where {|name| $name not-in $staged }
    | where {|name|
      ($name in $withdrawn) or ($refreshed | any {|stem|
        ($name == $"($stem).cld") or (is-signature-of $stem $name)
      }) or ($plan.publish and (stale-database $plan.directory $name))
    }

  if ($staged | is-not-empty) {
    ^($plan.clamscan) $"--database=($stage)" --no-summary $plan.empty
  }

  # An interrupted installation leaves no declared file unrecorded.
  write-manifest $manifest ($previous ++ $declared | uniq)
  for name in $staged {
    mv --force $"($stage)/($name)" $"($plan.directory)/($name)"
  }
  for name in $obsolete {
    rm $"($plan.directory)/($name)"
  }
  write-manifest $manifest $declared
  rm --recursive --force $stage

  if ($staged ++ $obsolete | is-not-empty) {
    touch $plan.changed
  }
}
