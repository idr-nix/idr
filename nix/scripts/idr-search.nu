use idr-nix-strings.nu [nix-string]

def list-catalog [indexes: list catalog: record stale: bool json: bool] {
  let entries = $indexes | each {|group|
    let entry = $group | first
    let names = open $entry.index | query db 'SELECT name FROM entries'
    if $json {
      $group | each {|alias|
        let scope = {input: $alias.input}
        let scope = if $alias.moduleClass? == null { $scope } else { $scope | insert moduleClass $alias.moduleClass }
        $names | each {|name| $name | merge $scope }
      } | flatten
    } else {
      $names | get name
    }
  } | flatten

  if $json {
    {
      snapshot: $catalog.snapshot
      stale: $stale
      system: $catalog.system
      total: ($entries | length)
      results: ($entries | sort-by name input)
    } | to json --raw | print
  } else if not ($entries | is-empty) {
    let names = $entries | uniq | sort | str join "\n"
    print --no-newline $"($names)\n"
  }
}

def search-catalog [kind: string query: string settings: record] {
  let limit = $settings.limit | default 20
  if $limit < 1 {
    error make {msg: "The result limit must be positive."}
  }
  if $settings.current and $settings.cached {
    error make {msg: "Choose either --current or --cached."}
  }
  let query = $query | str trim
  if $settings.list and ($query != "" or $settings.exact or $settings.full or $settings.limit != null) {
    error make {msg: "Use --list without a query, --exact, --full, or --limit."}
  }
  if not $settings.list and $query == "" {
    error make {msg: "Enter a search term or an exact attribute name, or use --list."}
  }
  let terms = $query
    | str replace --all --regex '[^\p{L}\p{N}]+' ' '
    | split row ' '
    | where {|term| $term != "" }
    | each {|term| '"' + $term + '"*' }
    | str join " AND "
  if not ($settings.list or $settings.exact) and $terms == "" {
    error make {msg: "Enter at least one letter or number, or use --exact."}
  }

  let job = if $kind == "packages" { "search-package-catalog" } else { "search-option-catalog" }
  let build = $env.IDR_BACKGROUND_BUILD?
  let snapshot = $env.IDR_SEARCH_SNAPSHOT?
  if $build == null or $snapshot == null or $snapshot == "" {
    error make {msg: "Run search from the IDR development shell."}
  }
  let readers = $env.IDR_GCROOT | path expand --no-symlink | path dirname | path join "search-readers"
  mkdir $readers
  let temporary = mktemp -d -p $readers $"($nu.pid).XXXXXX"
  try {
    let catalog = read-catalog $build $job $kind ($temporary | path join catalog) $snapshot $settings
    search-indexes $kind $query $terms $limit $catalog ($catalog.snapshot != $snapshot) $settings
  } catch {|error|
    rm --recursive $temporary
    error make $error.raw
  }
  rm --recursive $temporary
}

def read-catalog [build: string job: string kind: string pin: string snapshot: string settings: record] {
  let manifest = $env.IDR_GCROOT | path join $job
  if not ($manifest | path exists) {
    print --stderr $"Preparing the local ($kind) index."
  }
  let mode = if $settings.cached { "previous" } else { "current" }
  let result = run-external $build catalog $job $mode $pin | complete
  if $result.exit_code != 0 {
    let can_fallback = not ($settings.current or $settings.cached)
    let fallback_ready = $can_fallback and ((run-external $build catalog $job previous $pin | complete).exit_code == 0)
    if not $fallback_ready {
      error make {msg: ($result.stderr | str trim | default --empty $"Could not prepare the ($kind) catalog.")}
    }
    let log = $env.IDR_GCROOT | path expand --no-symlink | path dirname | path join builds $job build.log
    print --stderr $"Could not build the current ($kind) catalog. Using the last successful catalog. See ($log)."
  }

  let catalog = open --raw $pin | from json
  let stale = $catalog.snapshot != $snapshot
  if $stale and $settings.current {
    error make {msg: "The search catalog belongs to a different devshell snapshot. Reload this shell and try again."}
  }
  if $stale and not $settings.cached and $result.exit_code == 0 {
    print --stderr "The search catalog belongs to a different devshell snapshot. Reload this shell for matching results."
  }
  $catalog
}

def search-indexes [kind: string query: string terms: string limit: int catalog: record stale: bool settings: record] {
  let indexes = $catalog.entries | where {|entry|
    let input_matches = $settings.input == null or $entry.input == $settings.input
    let class_matches = $settings.moduleClass == null or $entry.moduleClass? == $settings.moduleClass
    $input_matches and $class_matches
  }
  if ($indexes | is-empty) {
    error make {msg: "No local catalog matches the input and module class filters."}
  }
  if $kind == "packages" and ($settings.input == null or $settings.input == "project") {
    let skipped = $catalog.skippedPackages? | default []
    if not ($skipped | is-empty) {
      print --stderr $"Some project packages could not be evaluated: ($skipped | str join ', ')"
    }
  }
  let groups = $indexes | sort-by input | group-by --to-table {|entry|
    [$entry.index ($entry.moduleClass? | default "")] | to json --raw
  } | get items
  if $settings.list {
    list-catalog $groups $catalog $stale $settings.json
    return
  }

  let batches = $groups | each {|group|
    let entry = $group | first
    let db = open $entry.index
    let rows = if $settings.exact {
      $db | query db 'SELECT name, description, details, 0 AS match_order, 0 AS scope, 1 AS total
                      FROM entries WHERE name = ?1' --params [$query]
    } else {
      $db | query db "SELECT entries.name, entries.description, entries.details,
                        CASE
                          WHEN entries.name = ?1 THEN 0
                          WHEN ?4 = 'packages' AND entries.details->>'mainProgram' = ?1 THEN 1
                          WHEN ?4 = 'packages' AND entries.details->>'pname' = ?1 THEN 2
                          ELSE 3
                        END AS match_order,
                        CASE WHEN ?4 = 'packages' AND instr(entries.name, '.') > 0 THEN 1 ELSE 0 END AS scope,
                        (SELECT count(*) FROM search WHERE search MATCH ?2) AS total
                      FROM search JOIN entries ON entries.rowid = search.rowid
                      WHERE search MATCH ?2
                      ORDER BY match_order, scope, bm25(search, 8.0, 1.0, 3.0), entries.name LIMIT ?3" --params [$query $terms $limit $kind]
    }
    {
      total: ($rows | get -o 0.total | default 0)
      # Merge by ordinal rank. FTS5's BM25 magnitudes depend on the local corpus.
      rows: ($rows | enumerate | each {|row|
        $row.item
        | merge ($entry | reject index)
        | insert inputs ($group | get input)
        | insert system $catalog.system
        | insert rank $row.index
        | insert class_order ($entry.moduleClass? | default "")
      })
    }
  }
  let total = $batches | get total | math sum
  let results = $batches | get rows | flatten | sort-by match_order scope rank name input class_order | first $limit
    | each {|row| $row | reject match_order scope rank total class_order }

  if $settings.json {
    {snapshot: $catalog.snapshot, stale: $stale, system: $catalog.system, total: $total, results: $results} | to json --raw | print
    return
  }
  print $"Showing ($results | length) of ($total) matches."
  if $settings.exact or $settings.full {
    for result in $results {
      print ($result | table --expand)
    }
  } else {
    for result in $results {
      let source = [$result.input ($result.details.version? | default $result.moduleClass?)]
        | compact --empty | str join ", "
      print $"($result.name) (char lparen)($source)(char rparen)"
      let summary = $result.description | str trim | lines | get -o 0 | default ""
      if $summary != "" { print $"  ($summary)" }
    }
  }
}

# Search package names, descriptions, and executable names.
#
# Search waits for the latest registered catalog by default. If the build fails,
# it warns and uses the last successful catalog when available.
def "main packages" [
  ...query: string
  --input(-i): string # Project or the name of a compatible Nixpkgs input
  --exact(-e) # Look up a package attribute by its exact name
  --list(-L) # List all candidate names. Use --json for input metadata
  --limit(-l): int # Maximum number of search results (default 20)
  --full(-f) # Include package metadata for each result
  --json(-j) # Output results, total matches, the indexed snapshot, and freshness
  --current(-C) # Require a catalog matching this devshell's snapshot
  --cached(-p) # Use the last successful catalog immediately. Wait if none exists yet
] {
  search-catalog packages ($query | str join " ") {
    input: $input, moduleClass: null, exact: $exact, list: $list, limit: $limit, full: $full, json: $json, current: $current, cached: $cached
  }
}

# Search documentation for options from the project and flake inputs.
#
# Search waits for the latest registered catalog by default. If the build fails,
# it warns and uses the last successful catalog when available.
def "main options" [
  ...query: string
  --input(-i): string # Project or a flake input name
  --class(-c): string # Module class, such as nixos, flake, or service
  --exact(-e) # Look up an option by its exact attribute path
  --list(-L) # List all candidate names. Use --json for input and class metadata
  --limit(-l): int # Maximum number of search results (default 20)
  --full(-f) # Include types, defaults, examples, and declarations
  --json(-j) # Output results, total matches, the indexed snapshot, and freshness
  --current(-C) # Require a catalog matching this devshell's snapshot
  --cached(-p) # Use the last successful catalog immediately. Wait if none exists yet
] {
  search-catalog options ($query | str join " ") {
    input: $input, moduleClass: $class, exact: $exact, list: $list, limit: $limit, full: $full, json: $json, current: $current, cached: $cached
  }
}

# Print nixd workspace settings for a machine.
def "main editor" [
  machine: string
  --vscode(-v) # Output settings for the Nix IDE extension
] {
  let root = ($env.PRJ_ROOT? | default $env.PWD) | path expand
  # A bare path in getFlake also copies ignored files such as .env and host keys.
  # Nix names the Git repository, and the project's directory in it.
  let metadata = do { cd $root; ^nix flake metadata --offline --no-write-lock-file --json . | complete }
  if $metadata.exit_code != 0 {
    error make {msg: $"Could not read the project's flake.\n($metadata.stderr | str trim)"}
  }
  let reference = $metadata.stdout | from json | get resolvedUrl
  let configuration = ^nix eval --offline --no-write-lock-file --json $"($reference)#nixosConfigurations" --apply builtins.attrNames | complete
  if $configuration.exit_code != 0 {
    error make {msg: $"Could not list the project's NixOS machines.\n($configuration.stderr | str trim)"}
  }
  let machines = $configuration.stdout | from json
  if $machine not-in $machines {
    error make {msg: $"Unknown NixOS machine ($machine). Available machines ($machines | str join ', ')."}
  }

  let target = $"(char lparen)builtins.getFlake (nix-string $reference)(char rparen).nixosConfigurations.(nix-string $machine)"
  let settings = {
    nixd: {
      nixpkgs: {expr: $"($target).pkgs"}
      options: {nixos: {expr: $"($target).options"}}
    }
  }
  if $vscode {
    {
      "nix.enableLanguageServer": true
      "nix.serverPath": "nixd"
      "nix.serverSettings": $settings
    } | to json
  } else {
    $settings | to json
  }
}

def main [] {
  help main
}
