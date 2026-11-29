top: {
  config,
  lib,
  self,
  ...
}: let
  certs = config.idr.certs;
in {
  # Certificates are the same on every system, and machines refer to them.
  options.idr.certs = lib.mkOption {
    description = "Certificates issued outside the target machines and stored in SOPS.";
    default = {};
    type = lib.types.attrsOf (lib.types.submodule ({name, ...}: {
      options = {
        name = lib.mkOption {
          type = lib.types.str;
          default = name;
          readOnly = true;
          description = "The certificate's name.";
        };
        sopsFile = lib.mkOption {
          type = lib.types.path;
          description = "Project SOPS JSON or YAML file receiving the certificate and private key.";
        };
        domains = lib.mkOption {
          type = lib.types.nonEmptyListOf lib.types.str;
          description = "Certificate domain names, including any wildcard names.";
        };
        email = lib.mkOption {
          type = lib.types.str;
          description = "ACME account contact email.";
        };
        legoFlags = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [];
          description = "Additional Lego flags, including the challenge provider.";
        };
        envRename = lib.mkOption {
          type = lib.types.attrsOf lib.types.str;
          default = {};
          description = "Environment variables to populate from differently named variables for this certificate.";
        };
        recipientMachines = lib.mkOption {
          type = lib.types.listOf lib.types.raw;
          default = [];
          example = lib.literalExpression "[ inputs.gateway.nixosConfigurations.ingress-1 ]";
          description = ''
            Machines of other projects that read this certificate; they become
            recipients of its SOPS file. Machines of the same project that use
            it become recipients without being listed.
          '';
        };
      };
    }));
  };

  config.perSystem = {
    config,
    pkgs,
    ...
  }: {
    packages.idr-update-certs = import ./package.nix {
      inherit pkgs;
      certs = lib.mapAttrs (name: cert: let
        path = toString cert.sopsFile;
      in
        builtins.removeAttrs cert ["name" "recipientMachines"]
        // {
          sopsFile =
            if lib.hasPrefix "${self}/" path
            then lib.removePrefix "${self}/" path
            else throw "Certificate ${name}: sopsFile must belong to the current project.";
        })
      certs;
    };
    devshells.default.commands = [
      {
        name = "idr-update-certs";
        package = config.packages.idr-update-certs;
        help = "Issue due certificates and save them in SOPS";
      }
    ];
  };
}
