# One batch of the Nixpkgs package inventory, walked like
# pkgs/top-level/packages-info.nix. Packages yield their indexed metadata;
# package sets yield their child paths for later batches.
{
  nixpkgs,
  pathsFile,
}: let
  pkgs = import nixpkgs {config = import (nixpkgs + "/pkgs/top-level/packages-config.nix");};
  root = pkgs // {recurseForDerivations = true;};
  fields = {
    description = null;
    longDescription = null;
    mainProgram = null;
    homepage = null;
    license = null;
    position = null;
    broken = null;
    unsupported = null;
  };
  visit = path: let
    name = pkgs.lib.showAttrPath path;
    value = builtins.foldl' (set: attribute: set.${attribute}) root path;
    result =
      if path == ["AAAAAASomeThingsFailToEvaluate"] || !(builtins.isAttrs value)
      then {}
      else if (value.type or null) == "derivation"
      then {
        packages = [
          {
            inherit name;
            value = {
              pname = value.pname or value.name;
              version = value.version or "";
              outputs = builtins.listToAttrs (map (output: {
                name = output;
                value = null;
              }) (value.outputs or []));
              meta = builtins.intersectAttrs fields (value.meta or {});
            };
          }
        ];
      }
      else if value.recurseForDerivations or false
      then {children = map (attribute: path ++ [attribute]) (builtins.attrNames value);}
      else {};
    # A package may throw on a system that it does not support.
    evaluated =
      builtins.addErrorContext "while evaluating package set attribute path '${name}'"
      (builtins.tryEval (builtins.deepSeq result result));
  in
    # A failure of the whole package set must fail the index.
    if path == [] || evaluated.success
    then result
    else {};
  results = map visit (builtins.fromJSON (builtins.readFile pathsFile));
in
  builtins.toJSON {
    packages = builtins.listToAttrs (builtins.concatMap (result: result.packages or []) results);
    children = builtins.concatMap (result: result.children or []) results;
  }
