_: {...}: {
  perSystem = {
    lib,
    pkgs,
    system,
    ...
  }: let
    graph = import ../../idr/devshell/input-graph.nix {inherit lib;};
    leaf = name: {
      outPath = "/${name}";
      narHash = name;
    };
    variant = value: {
      inherit (leaf "source") outPath;
      sourceInfo.narHash = "source";
      inputs.dependency = leaf value;
    };
    first = variant "one";
    second = variant "two";
    cycle = {
      inherit (first) outPath sourceInfo;
      inputs = {
        a = other;
        z = leaf "one";
      };
    };
    other = {
      inherit (second) outPath sourceInfo;
      inputs = {
        a = cycle;
        z = leaf "two";
      };
    };
    lockCycle = {
      outPath = ./fixtures/search-cycle;
      sourceInfo.narHash = "lock-cycle";
      inputs = {
        inherit p q r;
      };
    };
    lockedNode = a: z: {
      inherit (first) outPath sourceInfo;
      inputs = {inherit a z;};
    };
    p = lockedNode q (leaf "one");
    q = lockedNode r (leaf "one");
    r = lockedNode p (leaf "two");
    release = {
      outPath = ./fixtures/search-nixpkgs;
      sourceInfo = {
        narHash = "release";
        rev = "release-revision";
      };
      inherit (release.sourceInfo) narHash rev;
      inputs = {};
      legacyPackages.${system} = {};
      lib.nixosSystem = _: throw "package discovery forced NixOS";
    };
    nested = (variant "nested") // {inputs.archive = release;};
    project =
      (variant "root")
      // {
        inputs = {
          archive = release;
          mirror = release;
          inherit nested;
          unrelated = variant "unrelated";
        };
      };
    snapshot = graph.snapshot project system;
    doc = pkgs.writeText "search-fixture-options.json" (builtins.toJSON {
      "services.relay.enable" = {
        description = "Whether to enable the relay.";
        default = {
          _type = "literalExpression";
          text = "false";
        };
      };
    });
    optionData = {
      json-docs."(nixos)" = doc;
      input-json-docs = {};
    };
    plain = name: meta: (pkgs.writeText name "") // {inherit meta;};
    checked =
      (lib.evalModules {
        modules = [
          (import ../../idr/search/flake-module.nix {} {
            flake-parts-lib.mkPerSystemOption = module:
              lib.mkOption {
                type = lib.types.submodule {
                  imports = [module];
                  config._module.args = {inherit pkgs system;};
                  options.packages = lib.mkOption {type = lib.types.lazyAttrsOf lib.types.package;};
                  options.devshells = lib.mkOption {type = lib.types.attrs;};
                  options.idr.devshell.passthru = lib.mkOption {type = lib.types.lazyAttrsOf (lib.types.lazyAttrsOf lib.types.raw);};
                  options.idr.documentation.optionDocs = lib.mkOption {type = lib.types.raw;};
                };
              };
            inherit lib;
            self = project;
          })
          {
            perSystem = {
              idr.search.nixd.enable = false;
              idr.documentation.optionDocs.package = pkgs.callPackage ../../idr/documentation/option-docs.nix {
                inherit project system;
                json-docs = {};
                input-json-docs = {
                  archive = optionData;
                  mirror = optionData // {json-docs."(nixos)" = throw "identical Nixpkgs options were evaluated twice";};
                  nested = {
                    json-docs = {};
                    input-json-docs.archive = optionData;
                  };
                };
              };
              packages = {
                relay = plain "relay" {description = "A relay by exact attribute.";};
                service = (plain "service" {description = "A fixture";}) // {pname = "relay";};
                alpha = plain "alpha" {description = "Federation";};
                bravo = plain "bravo" {description = "Federation";};
                optional = assert false; pkgs.hello;
              };
            };
          }
        ];
      }).config.perSystem;
    tool = pkgs.writers.writeNuBin "fixture-tool" ''
      def --wrapped main [...arguments] { $arguments | each {|argument| $"<($argument)>" } | str join "\n" | print }
    '';
    deferredTool = pkgs.callPackage ../../idr/devshell/deferred-tool.nix {};
    # One attribute path per evaluation must give the same index.
    batchedIndex = pkgs.callPackage ../../idr/search/index.nix {} {
      inherit system;
      kind = "packages";
      release = true;
      source = release.outPath;
      batchSize = "1";
    };
    coldTool = pkgs.runCommand "cold-fixture-tool" {} "exit 1";
    launcher = deferredTool "fixture-tool" coldTool;
    warmLauncher = deferredTool "fixture-tool" tool;
  in {
    checks.search = assert graph.snapshot first system != graph.snapshot second system;
    assert graph.snapshot first system != graph.snapshot first "different-system";
    assert graph.snapshot first system == graph.snapshot (first // {outPath = "/store-copy";}) system;
    assert graph.snapshot first system
    != graph.snapshot (first
      // {
        outPath = "/source/nested";
        sourceInfo = first.sourceInfo // {outPath = "/source";};
      })
    system;
    assert (graph.serialize cycle).inputs.a.inputs.a == {ref = [];};
    assert (graph.serialize cycle).inputs.a.inputs.z.info.narHash == "two";
    assert (graph.serialize lockCycle).inputs.p.inputs.a.inputs.a.inputs.a == {ref = ["p"];};
    assert (graph.serialize lockCycle).inputs.p.inputs.a.inputs.a.inputs.z.info.narHash == "two";
      pkgs.runCommand "idr-search-check" {
        nativeBuildInputs = [pkgs.nushell pkgs.sqlite];
        inherit system snapshot batchedIndex;
        inherit tool launcher warmLauncher;
        packageCatalog = checked.idr.devshell.passthru.search.packages;
        optionCatalog = checked.idr.devshell.passthru.search.options;
      } ''
        nu -n --no-std-lib --no-history ${./fixtures/search.nu} ${../../scripts}/idr-search.nu
        touch "$out"
      '';
  };
}
