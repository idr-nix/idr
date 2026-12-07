{
  lib,
  json-docs,
  input-json-docs,
  project,
  system,
}: let
  inputGraph = import ../devshell/input-graph.nix {inherit lib;};
  nixpkgsKey = source:
    if !(source ? lib.nixosSystem)
    then null
    else inputGraph.snapshot source system;

  # Memoize Nixpkgs indexes before forcing their paths. Comparing outPaths only
  # afterwards repeats NixOS option evaluation for every occurrence in the graph.
  # The same Nixpkgs input uses the same fixed modules, without specialArgs.
  # Other module indexes keep their existing per-provider evaluation context.
  collectIndexes = node: source: {
    json-docs,
    input-json-docs,
    ...
  }: cache: let
    key =
      if json-docs ? "(nixos)"
      then nixpkgsKey source
      else null;
    value =
      if key != null && cache ? ${key}
      then cache.${key}
      else json-docs."(nixos)";
    ownDocs = json-docs // lib.optionalAttrs (key != null) {"(nixos)" = value;};
    initial = {
      docs = ownDocs;
      indexes = builtins.attrValues ownDocs;
      cache = cache // lib.optionalAttrs (key != null) {${key} = value;};
    };
  in
    lib.foldl'
    (outer: name: let
      input = source.inputs.${name};
      childNode = node.inputs.${name};
      child = collectIndexes childNode input input-json-docs.${name} outer.cache;
    in
      if childNode ? ref
      then outer
      else {
        inherit (child) cache;
        indexes = outer.indexes ++ child.indexes;
        docs =
          outer.docs
          // lib.mapAttrs' (label: doc: lib.nameValuePair "${name}:${label}" doc) child.docs;
      })
    initial
    (lib.reverseList (builtins.attrNames input-json-docs));
  collected = collectIndexes (inputGraph.serialize project) project {inherit json-docs input-json-docs;} {};
  # Schedule option JSON before the manifest forces its evaluation.
  # Stock Nix keeps evaluating them on demand.
  parallel = builtins.parallel or (_: result: result);
in
  parallel collected.indexes collected.docs
