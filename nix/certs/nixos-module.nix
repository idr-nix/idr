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
  # Whether the source is a certificate authority: its declaration says so, a
  # JSON file by what it holds.
  isAuthority = name: source:
    if source ? sopsFile
    # A declaration of a release without authorities has no word on it.
    then source.ca or false
    else lib.hasSuffix ".json" (toString source) && (lib.importJSON source) ? "${name}_ca_cert_unencrypted";
  certificateFields = {
    cert = "cert";
    certKey = "cert_key";
    certPem = "cert_pem";
  };
  authorityFields.caKey = "ca_key";
  fieldsOf = name: source:
    if isAuthority name source
    then authorityFields
    else certificateFields;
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
          (certificateFields // authorityFields)
          // {
            domains = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              description = "Domain names of the certificate, read from its JSON file during evaluation.";
            };
            caCert = lib.mkOption {
              type = lib.types.path;
              description = "The public certificate of a certificate authority, read from its JSON file during evaluation.";
            };
          };
      });
      readOnly = true;
      default = lib.mapAttrs (name: source:
        lib.mapAttrs (_: field: config.idr.secrets."${name}_${field}") (fieldsOf name source)
        // (
          if isAuthority name source
          then {caCert = top.idr-lib.certificateAuthority name (sopsFileOf source);}
          else {domains = top.idr-lib.certificateDomains name (sopsFileOf source);}
        ))
      sources;
      description = ''
        What idr.certs-source resolves to. A certificate has its chain, private
        key, combined PEM file and domain names; a certificate authority its
        private key and public certificate.
      '';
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
      (fieldsOf name source))
    sources;
  };
}
