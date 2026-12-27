top: {
  flake-parts-lib,
  lib,
  ...
}: {
  # Exported by the project, so its documentation evaluates this option too.
  options.perSystem = flake-parts-lib.mkPerSystemOption ({self', ...}: {
    options.documentationExample.package = lib.mkOption {
      type = lib.types.enum (builtins.attrNames self'.packages);
      default = "default";
      description = "Package used by the documentation example.";
    };
  });

  config.flake.modules.nixos.documentation-example = {
    lib,
    serviceDefaults,
    ...
  }: {
    options.services.documentationExample.endpoint = lib.mkOption {
      type = lib.types.str;
      default = serviceDefaults.endpoint;
      description = "Endpoint used by the documentation example service.";
    };
  };

  config.flake.modules.homeManager.documentation-example = {
    config,
    lib,
    ...
  }: {
    options.programs.documentationExample = {
      directory = lib.mkOption {
        type = lib.types.str;
        default = "/example";
        description = "Directory of the documentation example program.";
      };
      cache = lib.mkOption {
        type = lib.types.str;
        default = "${config.programs.documentationExample.directory}/cache";
        description = "Cache of the documentation example program.";
      };
    };
  };

  config.flake.modules.nixosTest.documentation-example = {
    lib,
    testDefaults,
    ...
  }: {
    options.documentationExample.endpoint = lib.mkOption {
      type = lib.types.str;
      default = testDefaults.endpoint;
      description = "Endpoint used by the documentation example test.";
    };
  };

  config.flake.modules.service.documentation-example = {
    lib,
    systemdPackage,
    ...
  }: let
    pkgs = top.inputs.idr.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  in {
    options.documentationExample.settings = lib.mkOption {
      type = (pkgs.formats.json {}).type;
      default = {};
      description = "Settings of the documentation example modular service.";
    };
  };

  config.perSystem.idr.documentation.specialArgs = {
    nixos.serviceDefaults.endpoint = "https://api.example.invalid";
    nixosTest.testDefaults.endpoint = "https://test.example.invalid";
  };
}
