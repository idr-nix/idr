top: {
  config,
  lib,
  ...
}: let
  sources = config.idr.certs-source;
  # A declaration, or a SOPS file, possibly one that Nix builds.
  sopsFileOf = source:
    if source ? sopsFile
    then source.sopsFile
    else source;
  fields = {
    cert = "cert";
    certKey = "cert_key";
    certPem = "cert_pem";
  };
in {
  key = toString ./nixos-module.nix;

  options.idr = {
    certs-source = lib.mkOption {
      type = top.idr-lib.types.certificates;
      default = {};
      example = lib.literalExpression ''[top.config.idr.certs."tls-<id>"]'';
      description = ''
        Certificates issued by idr-update-certs: their declarations in
        `idr.certs`, or their SOPS files indexed by certificate name.
      '';
    };
    certs = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options =
          lib.mapAttrs (_: _:
            lib.mkOption {
              type = top.idr-lib.types.secret;
              description = "Runtime certificate material and its access and reload metadata.";
            })
          fields
          // {
            domains = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              description = "Domain names of the certificate, read from its JSON file during evaluation.";
            };
          };
      });
      readOnly = true;
      default = lib.mapAttrs (name: source:
        lib.mapAttrs (_: field: config.idr.secrets."${name}_${field}") fields
        // {domains = top.idr-lib.certificateDomains name (sopsFileOf source);})
      sources;
      description = "Certificate chains, private keys, combined PEM files and domain names resolved from idr.certs-source.";
    };
  };

  config = lib.mkIf (sources != {}) {
    idr.secrets-source = lib.concatMapAttrs (name: source: let
      sopsFile = sopsFileOf source;
    in
      lib.mapAttrs' (_: field:
        lib.nameValuePair "${name}_${field}" {
          inherit sopsFile;
          recipientMachines = source.recipientMachines or [];
          format =
            if lib.hasSuffix ".json" (toString sopsFile)
            then "json"
            else "yaml";
        })
      fields)
    sources;
  };
}
