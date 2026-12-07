{lib}: let
  describe = input: let
    sourceInfo = input.sourceInfo or input;
    source = sourceInfo.outPath or input.outPath;
    outPath = toString input.outPath;
  in {
    inherit source;
    subdir =
      if outPath == toString source
      then ""
      else lib.removePrefix "${source}/" outPath;
    info = builtins.removeAttrs sourceInfo ["outPath"];
    flake = input ? inputs;
  };
  describeInputs = input: lib.mapAttrs (_: describe) (input.inputs or {});
  sameInput = left: right:
    describe left
    == describe right
    && describeInputs left == describeInputs right
    && builtins.elem (left.inputs or {}) [(right.inputs or {})];
  serialize = root: let
    lockFile = root.outPath + "/flake.lock";
    lock =
      if
        (builtins.isPath root.outPath || lib.hasPrefix "${builtins.storeDir}/" root.outPath)
        && builtins.pathExists lockFile
      then lib.importJSON lockFile
      else {};
    # Lock node names distinguish repeated instances of the same source in a
    # cycle. They only rule out matches. The live inputs still decide equality,
    # since --override-input can replace a locked edge.
    resolve = node: path:
      lib.foldl' (current: name: let
        edge =
          if current == null
          then null
          else lock.nodes.${current}.inputs.${name} or null;
      in
        if builtins.isList edge
        then resolve lock.root edge
        else edge)
      node
      path;
    visit = ancestors: path: lockNode: input: let
      previous =
        lib.findFirst (node:
          (lockNode == null || node.lockNode == null || node.lockNode == lockNode)
          && sameInput node.input input)
        null
        ancestors;
    in
      if previous != null
      then {ref = previous.path;}
      else
        describe input
        // {
          inputs = lib.mapAttrs (name:
            visit (ancestors ++ [{inherit path input lockNode;}]) (path ++ [name])
            (
              if lockNode == null
              then null
              else resolve lockNode [name]
            )) (input.inputs or {});
        };
  in
    visit [] [] (lock.root or null) root;
  identity = node:
    if node ? ref
    then node
    else
      # NAR hashes identify the source before and after lazy trees are copied
      # into the store. Keep the directory and resolved graph in the identity.
      (
        if node.info ? narHash
        then removeAttrs node ["source"]
        else node
      )
      // {inputs = lib.mapAttrs (_: identity) node.inputs;};
in {
  inherit serialize;
  snapshot = input: system:
    builtins.hashString "sha256" (builtins.unsafeDiscardStringContext (builtins.toJSON {
      inherit system;
      graph = identity (serialize input);
    }));
}
