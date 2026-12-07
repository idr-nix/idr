{
  stdenv,
  mdbook,
  idr-generate-docs,
  json-docs,
  input-json-docs,
  src,
  assets ? [],
  lib,
  nix-gitignore,
  nushell,
  writeText,
  # Include the files that declare documented options.
  sources ? true,
  # Include the input manuals linked from the inputs page.
  manuals ? true,
  # Keep book.toml's MathJax setting. MathJax then loads from its CDN.
  mathjaxCdn ? false,
  # Where option declarations are found: the project and each input by name.
  sourceRoots ? {
    project = src;
    inputs = {};
  },
  # Manual directories by their path under manuals/.
  inputManuals ? {},
  ...
}: let
  assetPaths = map (asset: lib.removePrefix "./" (lib.path.subpath.normalise asset)) assets;
  roots = writeText "idr-documentation-sources.json" (builtins.toJSON (lib.optionalAttrs sources sourceRoots));
  manualDirectories = writeText "idr-documentation-manuals.json" (builtins.toJSON (lib.optionalAttrs manuals inputManuals));
in
  stdenv.mkDerivation {
    src =
      nix-gitignore.gitignoreFilterSource
      (path: type: let
        relative = lib.removePrefix "${toString src}/" path;
      in
        type
        == "directory"
        || lib.hasSuffix ".md" path
        || builtins.elem relative ["book.toml" "book.toml.jinja"]
        || lib.any (asset: relative == asset || lib.hasPrefix "${asset}/" relative) assetPaths)
      [../../../.gitignore]
      src;
    nativeBuildInputs = [
      mdbook
      idr-generate-docs
      nushell
    ];

    name = "idr-docs";
    dontConfigure = true;

    buildPhase = ''
      runHook preBuild

      if ! [[ -f book.toml ]] && [[ -f book.toml.jinja ]]; then
        cp book.toml.jinja book.toml
      fi

      idr-generate-docs

      ${lib.optionalString (!mathjaxCdn) ''
        # MathJax would load from a CDN.
        export MDBOOK_OUTPUT__HTML__MATHJAX_SUPPORT=false
      ''}
      mdbook build --dest-dir book

      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall

      if [[ -f book/index.html ]]; then
        mkdir -p $out
        cp -Ta book $out/html
      else
        # With several renderers, mdBook writes each into its own directory.
        cp -Ta book $out
      fi
      if [[ -d $out/html ]]; then
        nu -n --no-std-lib --no-history ${../../scripts/idr-docs-publish.nu} publish \
          $out/html ${roots} ${manualDirectories} \
          ${lib.optionalString sources "--sources"} ${lib.optionalString manuals "--manuals"}
      fi
      cp -Ta docs $out/docs
      find . -path ./book -prune -o -path ./docs -prune -o \
        -type f -name '*.md' -exec cp --parents -t "$out" {} +

      runHook postInstall
    '';

    passthru = {
      inherit json-docs input-json-docs inputManuals;
      # The documentation job runs this to refresh docs/generated.
      generator = idr-generate-docs;
    };
  }
