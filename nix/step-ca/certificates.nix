# Certificates that step-ca issues to one service of the mesh each, whatever
# that service asks for: each is an ACME provisioner of its own, whose template
# holds the certificate. step-ca validates the mesh address of the instance
# that asks, which the mesh gives to instances of that service alone.
top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.step-ca;
  mesh = config.idr.mesh;
  request = import ./request.nix {inherit lib;};
  inherit (request) names;
  # An address as Go prints it, up to the part of the instance. A service ID
  # with a run of zeros, which Go shortens, is refused rather than mistaken.
  groups = map (group: lib.toLower (lib.toHexString (lib.fromHexString group)));
  addresses = service: lib.concatStringsSep ":" (groups (lib.splitString ":" mesh.ipv6Prefix ++ map (at: builtins.substring at 4 service) [0 4 8])) + ":";
  isAddress = name: lib.hasInfix ":" name || builtins.match "[0-9]+([.][0-9]+){3}" name != null;
  template = certificate: let
    body = {
      subject = lib.optionalAttrs (certificate.client != null) {
        inherit (certificate.client) commonName;
        organization = certificate.client.organizations;
      };
      dnsNames = lib.filter (name: !isAddress name) certificate.domains;
      ipAddresses = lib.filter isAddress certificate.domains;
      inherit (certificate) uris;
      keyUsage = ["digitalSignature"];
      extKeyUsage = lib.optional (certificate.domains != [] || certificate.client == null) "serverAuth" ++ lib.optional (certificate.client != null || certificate.domains == []) "clientAuth";
    };
  in ''
    {{- range .SANs }}{{ if not (hasPrefix ${builtins.toJSON (addresses certificate.service)} .Value) }}{{ fail (printf "%s is not an instance of ${certificate.service}" .Value) }}{{ end }}{{ end -}}
    ${builtins.toJSON body}
  '';
  provisioner = name: certificate: let
    duration = "${toString (certificate.validDays * 24)}h";
  in {
    type = "ACME";
    inherit name;
    challenges = ["http-01"];
    claims = {
      defaultTLSCertDuration = duration;
      maxTLSCertDuration = duration;
      # A renewal checks neither the address nor the template.
      disableRenewal = true;
    };
    options.x509.template = template certificate;
  };
  # Whether a service may ask for a name: one listed, or below "*.<domain>".
  permits = allowed: name: lib.any (entry: entry == name || lib.hasPrefix "*." entry && lib.hasSuffix (lib.removePrefix "*" entry) name) allowed;
  refused = name: certificate: let
    allowed = cfg.allowed.${certificate.service};
    client = certificate.client;
  in
    lib.optionals (cfg.allowed ? ${certificate.service}) (
      lib.filter (domain: !permits allowed.domains domain) certificate.domains
      ++ lib.filter (uri: !lib.elem uri allowed.uris) certificate.uris
      ++ lib.optionals (client != null) (
        lib.optional (!lib.elem client.commonName allowed.commonNames) client.commonName
        ++ lib.filter (organization: !lib.elem organization allowed.organizations) client.organizations
      )
    );
in {
  options.idr.step-ca = {
    challengePort = mkOption {
      type = types.port;
      default = 80;
      description = ''
        Port at which step-ca asks for the proof of an ACME client that the
        name or address is its own. It is the same for all clients, and other
        ones than `idr.certificates` expect 80. Choose another if services that
        use `idr.certificates` serve port 80 of their mesh address themselves.
      '';
    };
    certificates = mkOption {
      default = {};
      example = lib.literalExpression ''{drain = {service = "dddddddddddd"; client.commonName = "blue:drain";};}'';
      description = ''
        Certificates that instances of a mesh service get, by the name of
        their ACME provisioner. Services declare them in their
        `idr.certificates`, whose `module` this service imports.
      '';
      type = types.attrsOf (types.submodule {
        options =
          {
            service = mkOption {
              type = types.strMatching "[0-9a-f]{12}";
              description = "Mesh ID of the service whose instances get the certificate.";
            };
          }
          // request.options;
      });
    };
    allowed = mkOption {
      default = {};
      example = lib.literalExpression ''{dddddddddddd = {commonNames = ["blue:drain"]; domains = ["*.orders.example"];};}'';
      description = ''
        What a service may have in its certificates, by its mesh ID, such as one
        whose module comes from another project. The machine is not built if it
        asks for more. A service that is not listed gets what it asks for.
      '';
      type = types.attrsOf (types.submodule {
        options = {
          commonNames = names "Common names of its client certificates.";
          organizations = names "Organizations of its client certificates.";
          domains = names "Names and addresses of its server certificates. `*.<domain>` allows every name below the domain.";
          uris = names "URIs of its certificates.";
        };
      });
    };
  };

  config = lib.mkIf (cfg.certificates != {}) {
    assertions =
      [
        {
          assertion = mesh.enable;
          message = "idr.step-ca.certificates identifies services by their mesh addresses. Set idr.mesh.id of step-ca.";
        }
      ]
      ++ lib.mapAttrsToList (name: certificate: {
        assertion = refused name certificate == [];
        message = "idr.step-ca.certificates.${name}: idr.step-ca.allowed.${certificate.service} does not allow ${lib.concatStringsSep ", " (refused name certificate)}.";
      })
      cfg.certificates;
    idr.secrets-issuer-retention =
      top.idr-lib.issuerRetention cfg.key
      (86400 * lib.foldl' lib.max 0 (map (certificate: certificate.validDays) (lib.attrValues cfg.certificates)));
    idr.step-ca.settings = {
      dnsNames = ["${mesh.id}.mesh"];
      authority.provisioners = lib.mapAttrsToList provisioner cfg.certificates;
    };
  };
}
