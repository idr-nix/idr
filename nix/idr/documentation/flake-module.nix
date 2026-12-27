top: moduleArgs @ {
  lib,
  config,
  inputs,
  self,
  flake-parts-lib,
  withSystem,
  ...
}: let
  inherit (lib) mkOption types;
in {
  options.perSystem = flake-parts-lib.mkPerSystemOption ({
    config,
    system,
    pkgs,
    ...
  }: let
    moduleTypes = [
      {
        full = "nixos";
        short = "nixos";
      }
      {
        full = "flake";
        short = "flake";
      }
      {
        full = "devshell";
        short = "devshell";
      }
      {
        full = "homeManager";
        short = "home";
      }
      {
        full = "darwin";
        short = "darwin";
      }
      {
        full = "service";
        short = "service";
      }
      {
        full = "generic";
        short = "generic";
      }
      {
        full = "nixosTest";
        short = "nixos-test";
      }
    ];
    # Inputs reachable from a flake, named by their path from it, such as
    # `idr:sops-nix` in a downstream project. Three levels reach the inputs of
    # IDR's inputs; the nearest name comes first.
    inputSources = flake: let
      children = entry:
        lib.mapAttrsToList (name: input: {
          path = entry.path ++ [name];
          inherit input;
        }) (entry.input.inputs or {});
      first = children {
        path = [];
        input = flake;
      };
      second = lib.concatMap children first;
    in
      map (entry: {
        name = lib.concatStringsSep ":" entry.path;
        inherit (entry) input;
      }) (first ++ second ++ lib.concatMap children second);
    # A flake in a subdirectory has its outPath below its source's store path.
    sourceTree = flake: flake.sourceInfo.outPath or flake.outPath;
    # Replace store paths in declarations with paths relative to the documented flake's source,
    # or to one of its inputs as `<input>/path`, so the options JSON has no store paths.
    relativeDeclarations = flake: let
      # listToAttrs keeps the first, nearest name for each source.
      inputNames = builtins.listToAttrs (map (input: {
        name = builtins.unsafeDiscardStringContext (sourceTree input.input);
        value = input.name;
      }) (inputSources flake));
    in
      option:
        option
        // {
          declarations = map (declaration: let
            match = builtins.match "(${builtins.storeDir}/[^/]+)/(.*)" (toString declaration);
            storePath = builtins.elemAt match 0;
            path = builtins.elemAt match 1;
          in
            # The module system declares its own options in nixpkgs' lib/modules.nix.
            if declaration == "lib/modules.nix" && flake ? inputs.nixpkgs
            then "<nixpkgs>/${declaration}"
            else if match == null
            then declaration
            else if storePath == builtins.unsafeDiscardStringContext (sourceTree flake)
            then path
            else if inputNames ? ${storePath}
            then "<${inputNames.${storePath}}>/${path}"
            else declaration)
          option.declarations;
        };
    # Home Manager options, evaluated like its own docs-json.
    homeManagerDoc = input: let
      hmLib =
        (import "${input}/docs" ({inherit pkgs;} // lib.importJSON "${input}/release.json"))._internal.docsLib;
      # Refer to packages as `${pkgs.name}` instead of instantiating them.
      scrubDerivations = prefix:
        lib.mapAttrs (name: value: let
          path = "${prefix}.${name}";
        in
          if lib.isAttrs value
          then
            scrubDerivations path value
            // lib.optionalAttrs (lib.isDerivation value) {outPath = "\${${path}}";}
          else value);
    in
      pkgs.nixosOptionsDoc {
        warningsAreErrors = false;
        transformOptions = relativeDeclarations input;
        options =
          (hmLib.evalModules {
            modules =
              import "${input}/modules/modules.nix" {
                lib = hmLib;
                inherit pkgs;
                check = false;
              }
              ++ [
                {
                  _module.args = {
                    pkgs = lib.mkForce (scrubDerivations "pkgs" pkgs);
                    pkgs_i686 = lib.mkForce {};
                  };
                }
              ];
            class = "homeManager";
          }).options;
      };
    mkModuleDoc = {
      type,
      modules,
      source ? null,
    }: let
      evalModules =
        if type.full == "nixos" && source != null
        then args: inputs.nixpkgs.lib.nixosSystem (removeAttrs args ["class"] // {inherit system;})
        else lib.evalModules;
    in
      pkgs.nixosOptionsDoc {
        warningsAreErrors = false;
        transformOptions = option: let
          relative =
            relativeDeclarations (
              if source == null
              then self
              else source
            )
            option;
        in
          if source == null || !option.visible || option.internal
          then relative
          else
            lib.filterAttrs (field: value:
              !(builtins.elem field ["default" "example"])
              # tryEval alone does not force text inside rendered values.
              || (builtins.tryEval (builtins.deepSeq value true)).success)
            relative;
        options = let
          evaluated =
            (evalModules {
              modules =
                map
                (module:
                  if source == null
                  then module
                  else lib.setDefaultModuleLocation "${source}/flake.nix" module)
                (lib.unique modules)
                ++ [
                  {
                    config._module.check = false;
                    options._module.args = lib.mkOption {
                      internal = true;
                    };
                  }
                ]
                # sops-nix derives a default from Home Manager's own option.
                ++ lib.optional (type.full == "homeManager") {
                  options.xdg.configHome = lib.mkOption {
                    default = "";
                    internal = true;
                  };
                };
              specialArgs =
                {
                  inputs = {idr = top.self;} // inputs;
                  idr-lib = top.idr-lib;
                  modulesPath = "${inputs.nixpkgs}/nixos/modules";
                }
                // (lib.optionalAttrs (type.full == "flake") {
                  flake-parts-lib =
                    flake-parts-lib
                    // {
                      mkPerSystemOption = prev:
                        if builtins.isFunction prev
                        then
                          # The arguments that the option's module gets in this project,
                          # except those that belong to an evaluation.
                          flake-parts-lib.mkPerSystemOption (lib.mirrorFunctionArgs prev (args:
                              prev (args // {inherit system;} // removeAttrs config._module.args ["extendModules" "moduleType"])))
                        else flake-parts-lib.mkPerSystemOption prev;
                    };
                })
                # NixOS gives modular services this argument, from which they take pkgs.
                // (lib.optionalAttrs (type.full == "service") {
                  systemdPackage = pkgs.systemd;
                })
                // cfg.specialArgs.${type.full};
              class = type.full;
            }).options;
        in
          import ./recursion-guard.nix {
            inherit lib;
            options =
              if source == null
              then evaluated
              else
                import ./source-options.nix {
                  inherit lib source;
                  options = evaluated;
                };
          };
      };

    cfg = config.idr.documentation;
    parallel = builtins.parallel or (_: result: result);
    # Where declarations of documented options are found.
    sourceRoots = {
      project = "${sourceTree self}";
      inputs = builtins.listToAttrs (map (input: lib.nameValuePair input.name "${sourceTree input.input}") (inputSources self));
    };
    # Links declarations to the source copies in the documentation package.
    withSourceLinks = doc: let
      options = "${doc.optionsJSON}/share/doc/nixos/options.json";
    in
      doc.optionsCommonMark.overrideAttrs (previous: {
        nativeBuildInputs = previous.nativeBuildInputs ++ [pkgs.nushell];
        buildCommand =
          ''
            nu -n --no-std-lib --no-history ${../../scripts/idr-docs-publish.nu} link \
              ${options} "$TMPDIR/options.json"
          ''
          + builtins.replaceStrings [options] [''"$TMPDIR/options.json"''] previous.buildCommand;
      });
    perTypeDocs = lib.genAttrs' moduleTypes (type: let
      doc = mkModuleDoc {
        inherit type;
        modules = builtins.attrValues self.modules.${type.full};
      };
    in
      lib.nameValuePair type.full {
        md =
          if type.full == "flake"
          then
            # Flake option descriptions can cross-reference standard Nix option IDs.
            (withSourceLinks doc).overrideAttrs (previous: {
              extraArgs = previous.extraArgs ++ ["--anchor-style" "legacy" "--anchor-prefix" "opt-"];
              # Keep the original headings so mdBook still generates their existing IDs.
              buildCommand =
                previous.buildCommand
                + ''
                  ${pkgs.gnused}/bin/sed -i -E 's|^(## .*) \{#(opt-[^}]+)\}$|<a id="\2"></a>\n\n\1|' "$out"
                '';
            })
          else withSourceLinks doc;
        json = doc.optionsJSON;
        adoc = doc.optionsAsciiDoc;
      });
    docs = lib.genAttrs' moduleTypes (
      type: lib.nameValuePair type.short perTypeDocs.${type.full}.md
    );
    json-docs = lib.genAttrs' moduleTypes (
      type:
        lib.nameValuePair "(${type.short})"
        "${perTypeDocs.${type.full}.json}/share/doc/nixos/options.json"
    );
    resolvedInputs = self.inputs;
    hasBook = input: input ? idr.optionDocs.${system} && input ? packages.${system}.idr-docs;
    # Input manuals by their path under manuals/ in the documentation package.
    inputManuals =
      lib.concatMapAttrs (
        name: input:
          lib.optionalAttrs (hasBook input) {
            "${name}/book" = "${input.packages.${system}.idr-docs}/html";
          }
          // lib.optionalAttrs (input ? lib.nixosSystem) {
            "${name}/nixpkgs" = "${input.htmlDocs.nixpkgsManual.${system}}/share/doc/nixpkgs";
            "${name}/nixos" = "${
              input.htmlDocs.nixosManual.${
                system
              }
                or (input.lib.nixosSystem {
                inherit system;
                modules = [];
              }).config.system.build.manual.manualHTML
            }/share/doc/nixos";
          }
      )
      resolvedInputs;
    inputs-doc = let
      manual = path: page: "../../manuals/${path}/${page}";
      links = lib.concatLists (lib.mapAttrsToList (
          name: input:
            lib.optional (hasBook input) "- [${name}](${manual "${name}/book" "index.html"})"
            ++ lib.optional (input ? lib.nixosSystem) (lib.concatStringsSep ", " [
              "- ${name}: [nixpkgs manual](${manual "${name}/nixpkgs" "index.html"})"
              "[nixpkgs options](${manual "${name}/nixpkgs" "index.html#sec-config-options-reference"})"
              "[nixos manual](${manual "${name}/nixos" "index.html"})"
              "[nixos options](${manual "${name}/nixos" "options.html"})."
            ])
        )
        resolvedInputs);
    in
      pkgs.writeText "inputs.md" ''
        # Inputs
        ${lib.concatStringsSep "\n" links}
      '';
    input-json-docs =
      lib.concatMapAttrs
      (name: input: let
        optionData = input.idr.optionDocs.${system} or null;
        idr-input = optionData != null;
        nixpkgs-input = input ? lib.nixosSystem;
        other-input = !(idr-input || nixpkgs-input);
      in
        (lib.optionalAttrs idr-input {
          ${name} = {
            inherit (optionData.passthru) json-docs input-json-docs;
          };
        })
        // (lib.optionalAttrs nixpkgs-input {
          ${name} = {
            json-docs."(nixos)" = pkgs.callPackage ./nixos-options.nix {} input + "/share/doc/nixos/options.json";
            input-json-docs = {};
          };
        })
        // (lib.optionalAttrs other-input {
          ${name} = {
            json-docs =
              lib.foldl'
              (
                acc: type:
                  acc
                  // (lib.optionalAttrs (input ? "${type.full}Module"
                    || input ? "${type.full}Modules"
                    || input ? modules.${type.full}
                    || (type.full == "homeManager" && input ? lib.homeManagerConfiguration)) {
                    "(${type.short})" =
                      if (type.full == "homeManager" && input ? lib.homeManagerConfiguration)
                      then (homeManagerDoc input).optionsJSON + "/share/doc/nixos/options.json"
                      else let
                        modules =
                          lib.optionalAttrs (input ? "${type.full}Module") {
                            default = input."${type.full}Module";
                          }
                          // (lib.optionalAttrs (input ? "${type.full}Modules") (input."${type.full}Modules"))
                          // (lib.optionalAttrs (input ? modules.${type.full}) (input.modules.${type.full}));
                        namedModules = removeAttrs modules ["default"];
                      in
                        (mkModuleDoc {
                          inherit type;
                          source = input;
                          # Probe exports without forcing module bodies.
                          modules = builtins.attrValues (lib.filterAttrs (_: module: (builtins.tryEval module).success) (
                            if namedModules == {}
                            then modules
                            else namedModules
                          ));
                        }).optionsJSON
                        + "/share/doc/nixos/options.json";
                  })
              )
              {}
              moduleTypes;
            input-json-docs = {};
          };
        }))
      resolvedInputs;

    # Option Markdown for each module class can evaluate together.
    idr-generate-docs =
      parallel
      (map toString (builtins.attrValues docs))
      (pkgs.writeShellScriptBin "idr-generate-docs" ''
        set -e
        mkdir -p docs/generated
        temporary_directory=$(mktemp -d docs/.idr-generated.XXXXXX)
        trap 'rm -rf "$temporary_directory"' EXIT

        ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: doc: ''
            cp ${doc} "$temporary_directory/${name}-options.md"
          '')
          docs)}
        cp ${inputs-doc} "$temporary_directory/inputs.md"

        echo "# Lib" > "$temporary_directory/lib.md"

        ${lib.concatStringsSep "\n" (builtins.map (
            l: ''
              ${cfg.nixdoc.package}/bin/nixdoc \
                --file ${lib.escapeShellArg "${l.path}"} \
                --description ${lib.escapeShellArg l.description} \
                --category ${lib.escapeShellArg l.category} \
                --anchor-prefix ${lib.escapeShellArg l.anchorPrefix} \
                --prefix ${lib.escapeShellArg l.prefix} \
                >> "$temporary_directory/lib.md"
            ''
          )
          cfg.nixdoc.libs)}

        mv -ft docs/generated "$temporary_directory/"*
      '');
  in {
    options.idr.documentation = with lib; {
      optionDocs = mkOption {
        internal = true;
        readOnly = true;
        type = types.raw;
        description = "Shared option JSON for documentation, option search, and projects that use this one as an input.";
        default = {
          inherit json-docs input-json-docs;
          # Option search and other projects use this data without building the book.
          package = pkgs.callPackage ./option-docs.nix {
            inherit system json-docs input-json-docs;
            project = self;
          };
        };
      };
      enable = mkOption {
        description = ''
          Enable documentation helpers.
        '';
        type = types.bool;
        default = true;
      };
      assets = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["docs/assets" "LICENSE"];
        description = ''
          Additional project-relative files or directories to include in documentation
          builds. Markdown files and book configuration are included automatically.
        '';
      };
      mdbook.package = mkOption {
        type = types.package;
        default = top.self.packages.${system}.mdbook;
        defaultText = literalExpression "inputs.idr.packages.\${system}.mdbook";
        description = "mdBook package used to build the documentation and in the development shell. IDR's default includes fixes ahead of a Nixpkgs release.";
      };
      nixdoc = {
        package = mkOption {
          description = ''
            nixdoc package
          '';
          type = types.package;
          internal = true;
          defaultText = "nixdoc package";
          default = pkgs.nixdoc;
        };
        libs = mkOption {
          description = ''
            Creates documentation to provided list of nix files using [nixdoc](https://github.com/nix-community/nixdoc).

            Documentation will be generated at ./docs/generated/lib.md.
          '';
          type = types.listOf (types.submodule {
            options = {
              path = mkOption {
                description = ''
                  Path to the Nix file. Relative Nix paths resolve from the file
                  containing the declaration.
                '';
                type = types.path;
              };
              prefix = mkOption {
                description = ''
                  Prefix for the category (e.g. 'lib' or 'utils')
                '';
                type = types.str;
                default = "";
              };
              anchorPrefix = mkOption {
                description = ''
                  Prefix for anchor links
                '';
                type = types.str;
                default = "";
              };
              category = mkOption {
                description = ''
                  Name of the function category (e.g. 'strings', 'attrsets')
                '';
                type = types.str;
                default = "";
              };
              description = mkOption {
                description = ''
                  Description of the function category
                '';
                type = types.str;
                default = "";
              };
            };
          });
          default = [];
        };
      };
      specialArgs = {
        nixos = mkOption {
          description = ''
            Attributes which will be passed to evalModules on generating nixos module options documentation.
          '';
          type = types.attrsOf types.unspecified;
          default = {};
        };
        flake = mkOption {
          description = ''
            Attributes which will be passed to evalModules on generating flake module options documentation.
          '';
          type = types.attrsOf types.unspecified;
          default = {};
        };
        homeManager = mkOption {
          description = ''
            Attributes which will be passed to evalModules on generating home manager module options documentation.
          '';
          type = types.attrsOf types.unspecified;
          default = {};
        };
        devshell = mkOption {
          description = ''
            Attributes which will be passed to evalModules on generating devshell module options documentation.
          '';
          type = types.attrsOf types.unspecified;
          default = {};
        };
        darwin = mkOption {
          description = ''
            Arguments passed to evalModules when generating Darwin module option documentation.
          '';
          type = types.attrsOf types.unspecified;
          default = {};
        };
        service = mkOption {
          description = ''
            Arguments passed to evalModules when generating service module option documentation.
          '';
          type = types.attrsOf types.unspecified;
          default = {};
        };
        generic = mkOption {
          description = ''
            Attributes which will be passed to evalModules on generating nixos generic options documentation.
          '';
          type = types.attrsOf types.unspecified;
          default = {};
        };
        nixosTest = mkOption {
          description = ''
            Arguments passed to evalModules when generating NixOS test module option documentation.
          '';
          type = types.attrsOf types.unspecified;
          default = {};
        };
      };
      mk-docs = mkOption {
        description = ''
          Package that builds the project documentation using mdBook.
        '';
        type = types.package;
        internal = true;
        defaultText = "mk-docs package";
        default = pkgs.callPackage ./mk-docs.nix {
          stdenv = pkgs.stdenvNoCC;
          mdbook = cfg.mdbook.package;
          src = self;
          inherit (cfg) assets;
          inherit idr-generate-docs json-docs input-json-docs sourceRoots;
          # Manual derivations can evaluate together.
          inputManuals = parallel (builtins.attrValues inputManuals) inputManuals;
        };
      };
    };

    config = lib.mkIf cfg.enable {
      devshells.default = flake-parts-lib.importApply ./devshell.nix {
        mdbookPackage = cfg.mdbook.package;
        nixdocPackage = cfg.nixdoc.package;
      };
      # Launchers in the development shell build these on first use.
      idr.devshell.passthru.tools = {
        mdbook = lib.getBin cfg.mdbook.package;
        nixdoc = lib.getBin cfg.nixdoc.package;
      };
      packages.idr-docs = cfg.mk-docs.overrideAttrs (prevAttrs: {
        passthru = prevAttrs.passthru // perTypeDocs;
      });
      apps.idr-docs = {
        type = "app";
        meta.description = "Open the project documentation in a browser";
        program = toString (pkgs.writers.writeNu "idr-open-docs" ''
          # BROWSER lists browsers separated by colons, as for xdg-open.
          let browser = $env.BROWSER? | default "" | split row ":"
            | append ${
            if pkgs.stdenv.hostPlatform.isDarwin
            then "open"
            else "xdg-open"
          }
            | where {|browser| which $browser | is-not-empty }
            | get -o 0
            | default "${pkgs.w3m-nographics}/bin/w3m"
          let arguments = $env.BROWSER_ARGS? | default "" | split row " " | where {|argument| $argument != "" }
          exec $browser ...$arguments ${config.packages.idr-docs}/html/index.html
        '');
      };
    };
  });

  # Marks inputs built with IDR. Probing an input's packages for this instead
  # can evaluate unrelated outputs, such as microvm's NixOS systems.
  config.flake.idr.optionDocs =
    lib.genAttrs config.systems (system:
      withSystem system ({config, ...}: config.idr.documentation.optionDocs.package));
}
