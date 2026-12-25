# RustFS from nixpkgs at a later release, built as nixpkgs' own later package
# builds it. 1.1.0 starts no member without a local drive, recovers a first
# format that was interrupted, and adds a server pool to a running cluster.
{
  rustfs,
  fetchFromGitHub,
  fetchPnpmDeps,
  pnpm_11,
}:
rustfs.overrideAttrs (final: previous: {
  version = "1.1.0";
  src = fetchFromGitHub {
    owner = "rustfs";
    repo = "rustfs";
    tag = final.version;
    hash = "sha256-AttJ4goH2Dhdxoejg0drk296T6MjBWs+cX8ewo93hSk=";
  };
  cargoHash = "sha256-pf4FhC5dEEFm67v+71S4I6t2hEmmleB0hWQXRvsVfmg=";
  console = previous.console.overrideAttrs (console: _: {
    version = "0.1.52";
    src = fetchFromGitHub {
      owner = "rustfs";
      repo = "console";
      tag = "v${console.version}";
      hash = "sha256-BmQls4tLMCSp4MGQCA8QHNbMk7uh6aRIbAkrS8jpbls=";
    };
    pnpmDeps = fetchPnpmDeps {
      inherit (console) pname version src;
      pnpm = pnpm_11;
      fetcherVersion = 4;
      hash = "sha256-/WajWiWPIfSPx23eV0gDcnaxs9MOZtJ5HbQh697tCRY=";
    };
  });
  postPatch = ''
    # Gateway crates include files relative to their original workspace root.
    cp --recursive --no-target-directory ${final.cargoDeps.vendorStaging}/git/*/generated "$cargoDepsCopy/generated"

    rm -rf ./rustfs/static
    cp -rL ${final.console} ./rustfs/static
  '';
  meta =
    previous.meta
    // {
      changelog = "https://github.com/rustfs/rustfs/releases/tag/${final.version}";
      position = "${toString ./package.nix}:1";
    };
})
