# Valkey from nixpkgs at a later patch release of the same series: 9.1.4
# carries the security and Sentinel fixes that the pinned nixpkgs' 9.1.3
# lacks. Build options and patches stay nixpkgs'. With useSystemJemalloc =
# false, Valkey builds its own jemalloc, which active defragmentation needs.
{
  valkey,
  fetchFromGitHub,
  useSystemJemalloc ? true,
}:
(valkey.override {inherit useSystemJemalloc;}).overrideAttrs (finalAttrs: previous: {
  version = "9.1.4";
  src = fetchFromGitHub {
    owner = "valkey-io";
    repo = "valkey";
    rev = finalAttrs.version;
    hash = "sha256-NAjiY5bhrYGUY76S9shjT3baaIbH8fTI/CLd9MWYxI8=";
  };
  meta =
    previous.meta
    // {
      changelog = "https://github.com/valkey-io/valkey/releases/tag/${finalAttrs.version}";
      position = "${toString ./package.nix}:1";
    };
})
