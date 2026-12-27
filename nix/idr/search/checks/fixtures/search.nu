def ensure [condition: bool message: string] {
  if not $condition { error make {msg: $message} }
}

def --wrapped search [...arguments] {
  ^$nu.current-exe -n --no-std-lib --no-history $env.TEST_SCRIPT ...$arguments | complete
}

def json [] {
  let result = $in
  ensure ($result.exit_code == 0) $"search failed: ($result.stderr)"
  $result.stdout | from json
}

def fails-with [message: string] {
  let result = $in
  ensure ($result.exit_code != 0) "search succeeded unexpectedly"
  ensure ($"($result.stdout)($result.stderr)" | str contains $message) $"missing message ($message): ($result.stderr)"
}

def executable [path: string script: string] {
  $"#!($nu.current-exe)\n($script)" | save --force $path
  ^chmod +x $path
}

def main [script: path] {
  $env.TEST_SCRIPT = $script
  $env.IDR_SEARCH_SNAPSHOT = $env.snapshot
  $env.IDR_GCROOT = $env.TMPDIR | path join gcroot
  $env.IDR_BACKGROUND_BUILD = $env.TMPDIR | path join catalog
  $env.TEST_WORKER_LOG = $env.TMPDIR | path join worker.log
  $env.TEST_PACKAGE_CATALOG = $env.packageCatalog
  $env.TEST_OPTION_CATALOG = $env.optionCatalog
  $env.TEST_TOOL = $env.tool
  $env.TEST_SYSTEM = $env.system
  $env.IDR_TOOL_SOURCE = "/fixture"
  let bin = $env.TMPDIR | path join bin
  mkdir $env.IDR_GCROOT $bin

  executable $env.IDR_BACKGROUND_BUILD '
    def main [action: string kind: string mode: string pin: string] {
      if $action != "catalog" { exit 1 }
      let catalog = match $kind {
        "search-package-catalog" => $env.TEST_PACKAGE_CATALOG
        "search-option-catalog" => $env.TEST_OPTION_CATALOG
        _ => { exit 1 }
      }
      $"($mode)\n" | save --append $env.TEST_WORKER_LOG
      if ($env.TEST_FAIL_REFRESH? == "yes") and $mode == "current" {
        print --stderr "deliberate refresh failure"
        exit 1
      }
      ^ln -s $catalog $pin
    }
  '
  ^ln -s $env.packageCatalog ($env.IDR_GCROOT | path join search-package-catalog)
  ^ln -s $env.optionCatalog ($env.IDR_GCROOT | path join search-option-catalog)

  let packages = open $env.packageCatalog
  ensure (($packages.entries | get input) == [project archive mirror] and $packages.entries.1.index == $packages.entries.2.index) "package catalog entries"
  ensure ($packages.skippedPackages == [optional]) "skipped packages"
  let options = open $env.optionCatalog
  ensure (($options.entries | get input) == [archive mirror nested:archive] and ($options.entries | get index | uniq | length) == 1) "option catalog entries"

  let relay = search packages relay -j | json
  ensure (($relay.results | get name | first 3) == [relay runner service] and $relay.total == 3) "relay results"
  ensure ($relay.stale == false and $relay.snapshot == $env.IDR_SEARCH_SNAPSHOT and ($relay.system | describe) == "string") "relay catalog"
  ensure ($relay.results.1.inputs == [archive mirror] and $relay.results.1.revision == "release-revision") "relay provenance"
  let federation = search packages federation -j | json
  ensure ($federation.total == 4 and ($federation.results | get name) == [alpha yankee bravo zulu]) "federation results"
  let limited = search packages federation -l 2 -j | json
  ensure ($limited.total == 4 and ($limited.results | get name) == [alpha yankee]) "limited results"
  let filtered = search packages runner -e -i mirror -j
  ensure ($filtered.stderr | is-empty) "filtered search warned"
  let runner = $filtered | json
  ensure ($runner.total == 1 and $runner.results.0.input == "mirror" and $runner.results.0.details.mainProgram == "relay") "filtered result"
  let skipped = search packages optional -e -i project -j
  ensure (($skipped | json).total == 0 and ($skipped.stderr | str contains "could not be evaluated: optional")) "skipped package"
  let platform = search packages platform-check -e -i archive -j | json
  ensure ($platform.total == 1 and $platform.results.0.description == $platform.system) "evaluation system"
  let walked = search packages walked -i archive -j | json
  ensure ($walked.total == 1 and $walked.results.0.name == "walked.nested") "walked package set"
  let entries = "SELECT name, description, keywords, details FROM entries ORDER BY name"
  ensure ((^sqlite3 $packages.entries.1.index $entries) == (^sqlite3 $env.batchedIndex $entries)) "batched inventory"

  let option = search options services.relay.enable -e -c nixos -j | json
  ensure ($option.total == 1 and $option.results.0.inputs == [archive mirror nested:archive]) "option inputs"
  let nested = search options services.relay.enable -e -i nested:archive -c nixos -j | json
  ensure ($nested.total == 1 and $nested.results.0.input == "nested:archive" and $nested.results.0.details.default.text == "false") "nested option"
  let listed = search options --list --class nixos -j | json
  ensure ($listed.total == 3 and ($listed.results | get input) == [archive mirror nested:archive] and ($listed.results | get moduleClass | uniq) == [nixos]) "option list"
  ensure (((search options -L -i mirror).stdout | str trim) == "services.relay.enable") "filtered option names"
  ensure (((search options -L).stdout | str trim) == "services.relay.enable") "option names"
  for arguments in [[packages nevermatch -j] [packages nevermatch -e -i archive -j]] {
    let none = search ...$arguments | json
    ensure ($none.total == 0 and $none.results == []) $"no results for ($arguments)"
  }
  search options -L -i missing | fails-with "No local catalog matches"

  let fallback = with-env {TEST_FAIL_REFRESH: yes IDR_SEARCH_SNAPSHOT: new} { search packages runner -e -j }
  ensure (($fallback | json).stale and ($fallback | json).total == 1) "fallback catalog"
  ensure ($fallback.stderr | str contains "Using the last successful catalog") "fallback warning"
  with-env {TEST_FAIL_REFRESH: yes} { search packages runner -e -C } | fails-with "deliberate refresh failure"
  with-env {IDR_SEARCH_SNAPSHOT: new} { search packages runner -e -C } | fails-with "different devshell snapshot"
  let cached = with-env {TEST_FAIL_REFRESH: yes IDR_SEARCH_SNAPSHOT: new} { search packages runner -e -i mirror -p -j }
  ensure (($cached | json).stale and ($cached | json).total == 1 and ($cached.stderr | is-empty)) "cached catalog"
  ensure ((open --raw $env.TEST_WORKER_LOG | lines | last) == "previous") "cached catalog refreshed the previous request"

  executable ($bin | path join nix) '
    def --wrapped main [...arguments] {
      match $arguments.0 {
        "flake" => { print ({resolvedUrl: "git+file:///fixture?dir=nested"} | to json --raw) }
        "eval" if "git+file:///fixture?dir=nested#nixosConfigurations" in $arguments => { print ([alpha beta] | to json --raw) }
        "build" => {
          let expected = [--no-write-lock-file --no-link --print-out-paths $"path:/fixture#packages.($env.TEST_SYSTEM).default.passthru.tools.fixture-tool"]
          if ($arguments | skip 1) != $expected or $env.TEST_DISALLOW_NIX? == "yes" { exit 1 }
          print $env.TEST_TOOL
        }
        _ => { exit 1 }
      }
    }
  '
  $env.PATH = $env.PATH | prepend $bin
  let machines = '(builtins.getFlake "git+file:///fixture?dir=nested").nixosConfigurations'
  let vscode = search editor beta --vscode | json
  ensure ($vscode."nix.serverPath" == "nixd" and $vscode."nix.serverSettings".nixd.nixpkgs.expr == $'($machines)."beta".pkgs') "VS Code settings"
  let settings = search editor alpha | json
  ensure ($settings.nixd.options.nixos.expr == $'($machines)."alpha".options') "nixd settings"
  search editor nonexistent | fails-with "Unknown NixOS machine"

  let expected = ["<two words>" "<>" "<--flag>"]
  ensure ((^($env.launcher | path join bin fixture-tool) "two words" "" "--flag" | lines) == $expected) "cold launcher"
  let warm = with-env {TEST_DISALLOW_NIX: yes} {
    hide-env IDR_TOOL_SOURCE
    ^($env.warmLauncher | path join bin fixture-tool) "two words" "" "--flag" | lines
  }
  ensure ($warm == $expected) "warm launcher"
}
