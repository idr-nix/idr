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
    type = lib.types.attrsOf (lib.types.submodule ({
      name,
      config,
      ...
    }: {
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
          type = lib.types.listOf lib.types.str;
          default = [];
          description = ''
            Certificate domain names, including any wildcard names. For a
            certificate authority, the names and IP addresses that it may
            sign for; an empty list allows any.
          '';
        };
        ca = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Whether `idr-update-certs` makes a certificate authority of its
            own, valid without end, instead of asking an ACME authority for a
            certificate. Programs that hold its key issue their certificates
            themselves; programs that connect to them trust `caCert`.
          '';
        };
        renewAfter = lib.mkOption {
          type = lib.types.ints.positive;
          default =
            if config.ca
            then 90
            else 30;
          defaultText = lib.literalExpression "if ca then 90 else 30";
          description = "Days in use after which `idr-update-certs` replaces the certificate or the authority.";
        };
        caCert = lib.mkOption {
          type = lib.types.path;
          readOnly = true;
          default = top.idr-lib.certificateAuthority name config.sopsFile;
          defaultText = lib.literalMD "a file of the store";
          description = ''
            Path to the PEM file in the Nix store with the public certificate
            of a certificate authority. Requires a JSON `sopsFile`.
          '';
        };
        email = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "ACME account contact email; required unless `ca` is set.";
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
        assert lib.assertMsg (cert.ca || cert.email != null) "Certificate ${name}: set its email, the ACME account's contact.";
        assert lib.assertMsg (cert.ca || cert.domains != []) "Certificate ${name}: set its domains.";
        # The authority's certificate is left out: reading it needs it to exist.
          builtins.removeAttrs cert ["name" "recipientMachines" "caCert"]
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
