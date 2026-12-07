# Lists Nixpkgs packages for the search index in batches of attribute paths.
# Separate evaluations keep the evaluator's memory bounded by the batch size
# instead of growing with the whole package set.

def batch-size [] {
  let configured = $env.IDR_SEARCH_BATCH_SIZE? | default ""
  if $configured != "" {
    let size = try { $configured | into int } catch { 0 }
    if $size < 1 {
      error make {msg: $"IDR_SEARCH_BATCH_SIZE must be a positive integer, not ($configured)."}
    }
    return $size
  }
  # Larger batches finish sooner; below 2 GB smaller ones keep each
  # evaluation close to the size of Nixpkgs itself.
  let available = try { (sys mem).available } catch { 0B }
  if $available >= 2GB { 10000 } else { 2500 }
}

def main [walk: path nixpkgs: path system: string output: path] {
  let size = batch-size
  print $"Evaluating the package inventory in batches of ($size) attribute paths"
  mkdir $output
  mut queue = [[]]
  mut batch = 0
  while ($queue | is-not-empty) {
    let paths = $"paths-($batch).json" | path expand
    $queue | first $size | to json --raw | save --force $paths
    $queue = $queue | skip $size
    let result = $output | path join $"($batch).json"
    ^nix-instantiate --eval --raw --option system $system --arg nixpkgs $nixpkgs --argstr pathsFile $paths $walk out> $result
    $queue = $queue ++ (open --raw $result | from json | get children)
    $batch += 1
  }
}
