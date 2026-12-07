_: {
  flake-parts-lib,
  lib,
  self,
  ...
}: {
  options.perSystem = flake-parts-lib.mkPerSystemOption ({
    config,
    pkgs,
    system,
    ...
  }: let
    cfg = config.idr.search;
    inputGraph = import ../devshell/input-graph.nix {inherit lib;};
    snapshot = inputGraph.snapshot self system;
    mkIndex = pkgs.callPackage ./index.nix {};
    deferredTool = pkgs.callPackage ../devshell/deferred-tool.nix {};
    nixdLauncher = deferredTool "nixd" cfg.nixd.package;
    provenance = source: {
      revision = source.rev or (source.narHash or null);
      sourcePath = source.outPath or null;
    };
    catalog = kind: fields:
      pkgs.writeTextFile {
        name = "idr-search-${kind}.json";
        text = builtins.toJSON ({inherit snapshot system;} // fields);
      };

    optionIndexes = lib.mapAttrsToList (label: source: let
      parts = lib.splitString ":" label;
      inputPath = lib.init parts;
      input = lib.foldl' (flake: name: (flake.inputs or {}).${name} or {}) self inputPath;
    in
      provenance input
      // {
        input =
          if inputPath == []
          then "project"
          else lib.concatStringsSep ":" inputPath;
        moduleClass = lib.removeSuffix ")" (lib.removePrefix "(" (lib.last parts));
        index = mkIndex {
          inherit source;
          kind = "options";
        };
      })
    config.idr.documentation.optionDocs.package.passthru.optionsFile;

    projectMetadata = lib.mapAttrs (name: package: let
      metadata = {
        pname = package.pname or name;
        version = package.version or "";
        # Same shape as the Nixpkgs inventory from inventory.nix.
        outputs = lib.genAttrs (package.outputs or []) (_: null);
        meta = lib.filterAttrs (field: _:
          builtins.elem field ["description" "longDescription" "mainProgram" "homepage" "license" "platforms" "position" "broken" "unsupported"])
        (package.meta or {});
      };
    in
      builtins.tryEval (builtins.deepSeq metadata metadata))
    (removeAttrs config.packages ["default"]);
    projectInventory = pkgs.writeText "idr-search-project-packages.json" (
      builtins.unsafeDiscardStringContext (builtins.toJSON {
        packages = lib.mapAttrs (_: result: result.value) (lib.filterAttrs (_: result: result.success) projectMetadata);
      })
    );
    packageIndexes =
      [
        (provenance self
          // {
            input = "project";
            index = mkIndex {
              kind = "packages";
              source = projectInventory;
            };
          })
      ]
      ++ lib.mapAttrsToList (name: input:
        provenance input
        // {
          input = name;
          index = mkIndex {
            inherit system;
            kind = "packages";
            release = true;
            source = input.outPath;
            # Empty in pure evaluation; the background worker evaluates
            # impurely when the shell sets it.
            batchSize = builtins.getEnv "IDR_SEARCH_BATCH_SIZE";
          };
        }) (lib.filterAttrs (_: input:
        input ? lib.nixosSystem
        && input ? legacyPackages.${system}
        && builtins.pathExists "${input}/pkgs/top-level/packages-config.nix")
      self.inputs);

    search = pkgs.writers.writeNuBin "idr-search" ''
      source ${../../scripts}/idr-search.nu
    '';
  in {
    options.idr.search = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable local package and option discovery in the development shell.";
      };
      nixd.enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Provide the nixd language server in the development shell.";
      };
      nixd.package = lib.mkPackageOption pkgs "nixd" {};
    };

    config = lib.mkMerge [
      (lib.mkIf cfg.nixd.enable {
        idr.devshell.passthru.tools.nixd = lib.getBin cfg.nixd.package;
        devshells.default.packages = [nixdLauncher];
      })
      (lib.mkIf cfg.enable {
        # Background jobs build these from the devshell package.
        idr.devshell.passthru.search = {
          options = catalog "options" {entries = optionIndexes;};
          packages = catalog "packages" {
            entries = packageIndexes;
            skippedPackages = builtins.attrNames (lib.filterAttrs (_: result: !result.success) projectMetadata);
          };
        };
        devshells.default = {
          env = [
            {
              name = "IDR_SEARCH_SNAPSHOT";
              value = snapshot;
            }
          ];
          commands = [
            {
              category = "documentation";
              name = "idr-search";
              package = search;
              help = "Find local Nix packages and options";
            }
          ];
        };
      })
    ];
  });
}
