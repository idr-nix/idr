{
  idr,
  project,
  system,
  documentation,
  searchCatalogs,
}: {
  lib,
  pkgs,
  ...
}: let
  idrSource = import ./offline-source.nix {
    inherit lib pkgs;
    inherit idr;
  };
  projectSource = import ./offline-source.nix {
    inherit lib pkgs;
    idr = project;
  };
  jobs =
    lib.genAttrs (["documentation-tools"] ++ builtins.attrNames idr.legacyPackages.${system}.idrOfflineDependencies) (name: {
      source = toString (
        if name == "documentation-tools"
        then projectSource
        else idrSource
      );
      attribute = "packages.${system}.default.passthru.deps.${name}";
    })
    // lib.optionalAttrs documentation {
      documentation = {
        source = toString projectSource;
        attribute = "packages.${system}.idr-docs.generator";
        generateDocs = true;
      };
    }
    // lib.optionalAttrs searchCatalogs {
      search-option-catalog = {
        source = toString projectSource;
        attribute = "packages.${system}.default.passthru.search.options";
      };
      search-package-catalog = {
        source = toString projectSource;
        attribute = "packages.${system}.default.passthru.search.packages";
        environment = ["IDR_SEARCH_BATCH_SIZE"];
      };
    };
  jobFile = pkgs.writeText "idr-background-builds.json" (builtins.toJSON jobs);
  builder =
    pkgs.writers.writeNuBin "idr-build-background" {
      makeWrapperArgs = [
        "--set"
        "IDR_BACKGROUND_BUILDS"
        "${jobFile}"
        "--prefix"
        "PATH"
        ":"
        (lib.makeBinPath ([pkgs.coreutils pkgs.daemonize pkgs.execline pkgs.flock] ++ lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.procps))
      ];
    } ''
      source ${../../scripts/idr-build-background.nu}
    '';
in {
  env = [
    {
      name = "IDR_BACKGROUND_BUILD";
      value = lib.getExe builder;
    }
    {
      name = "IDR_TOOL_SOURCE";
      value = toString projectSource;
    }
  ];
  devshell.startup.idr-build-background.text = ''
    if [ -z "''${IDR_NO_BACKGROUND_BUILDS:-}" ]; then
      ${lib.getExe builder} start
    fi
  '';
}
