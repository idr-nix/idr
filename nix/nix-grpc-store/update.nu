# Moves the flake's nix-grpc-store input to upstream's newest release tag,
# from the project's root.

def main [] {
  let input = "Mic92/nix-grpc-store?shallow=1&ref=refs/tags/"
  let newest = ^git ls-remote --tags --refs https://github.com/Mic92/nix-grpc-store "v*"
    | lines
    | each {|line| $line | split row "refs/tags/" | last }
    | where {|tag| $tag =~ '^v[0-9]+(\.[0-9]+)*$' }
    | sort --natural
    | last
  let flake = open --raw flake.nix
  let pinned = $flake | parse --regex 'Mic92/nix-grpc-store\?shallow=1&ref=refs/tags/(?<tag>v[0-9.]+)' | get tag | first
  if $pinned == $newest {
    print $"nix-grpc-store is at ($pinned), upstream's newest release"
    return
  }
  $flake | str replace $"($input)($pinned)" $"($input)($newest)" | save --force flake.nix
  ^nix flake update nix-grpc-store
  print $"nix-grpc-store: ($pinned) to ($newest)"
}
