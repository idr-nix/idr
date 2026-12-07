top: {
  flake.modules.nixos.documentation-example = {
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

  flake.modules.service.documentation-example = {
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

  perSystem.idr.documentation.specialArgs.nixos.serviceDefaults.endpoint = "https://api.example.invalid";
}
