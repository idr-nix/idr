# mdBook ahead of a release with the fix for links to README chapters
# (https://github.com/rust-lang/mdBook/pull/3244).
{
  fetchFromGitHub,
  mdbook,
}:
mdbook.overrideAttrs {
  version = "0.5.4-unstable-2026-10-27";
  src = fetchFromGitHub {
    owner = "rust-lang";
    repo = "mdBook";
    rev = "b60b3ee736a327305ecdefd5768b42d95eb05b56";
    hash = "sha256-1kocaY+cdWRaaj3sfpjwjEM7LZpRPtpBFvT/UrLj4r4=";
  };
  cargoHash = "sha256-TQuLHe3q1iUy1calH8FoFzk/4VnR9vVVs/Xf5iQ92vI=";
}
