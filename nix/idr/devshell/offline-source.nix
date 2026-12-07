{
  lib,
  pkgs,
  idr,
}: let
  inputGraph = import ./input-graph.nix {inherit lib;};
  inputs = pkgs.writeText "idr-offline-inputs.json" (builtins.toJSON (inputGraph.serialize idr));
  flake = pkgs.writeText "idr-offline-flake.nix" ''
    {
      outputs = { self }: let
        graph = builtins.fromJSON (builtins.readFile ./inputs.json);
        sourceKey = node: builtins.hashString "sha256" (builtins.toJSON [ node.source node.info.narHash ]);
        collectSources = node: if node ? ref then {} else
          builtins.foldl' (sources: child: sources // collectSources child) {
            "''${sourceKey node}" = builtins.fetchTree {
              type = "path";
              path = node.source;
              inherit (node.info) narHash;
            };
          } (builtins.attrValues node.inputs);
        # Shared source accessors keep declaration paths identical with lazy trees.
        sources = collectSources graph;
        load = node: if node ? ref then
          builtins.foldl' (input: name: input.inputs.''${name}) root node.ref
        else let
          source = sources.''${sourceKey node};
          sourceInfo = node.info // { outPath = source.outPath; };
          outPath = source.outPath + (if node.subdir == "" then "" else "/" + node.subdir);
          inputs = builtins.mapAttrs (_: load) node.inputs;
          outputs = (import (outPath + "/flake.nix")).outputs (inputs // { self = result; });
          result = if node.flake then outputs // sourceInfo // {
            inherit inputs outPath outputs sourceInfo;
            _type = "flake";
          } else sourceInfo // { inherit outPath sourceInfo; };
        in result;
        root = load graph;
      in { packages = root.packages; };
    }
  '';
in
  pkgs.runCommand "idr-offline-source" {} ''
    mkdir -p "$out"
    cp ${inputs} "$out/inputs.json"
    cp ${flake} "$out/flake.nix"
  ''
