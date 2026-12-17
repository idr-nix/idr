# What a certificate says and how long it is valid, as a service asks for it
# and as step-ca issues it.
{lib}: let
  inherit (lib) mkOption types;
  # What the Go template of an issued certificate would read as its own.
  plain = types.addCheck types.nonEmptyStr (text: !(lib.hasInfix "{{" text)) // {description = "non-empty string without {{";};
  names = description:
    mkOption {
      type = types.listOf plain;
      default = [];
      # A service that runs several instances can declare each name with each.
      apply = lib.unique;
      inherit description;
    };
in {
  inherit names;
  options = {
    domains = names "DNS names and IP addresses of a server. With any, the certificate is one for a server.";
    uris = names "URIs that identify the holder, such as a SPIFFE ID. With neither `domains` nor `client`, the certificate is for a server and a client.";
    client = mkOption {
      type = types.nullOr (types.submodule {
        options = {
          commonName = mkOption {
            type = plain;
            description = "Common name, which a server can take as the client's user name.";
          };
          organizations = names "Organizations, which a server can take as the client's groups.";
        };
      });
      default = null;
      description = "Whom the certificate identifies as a client.";
    };
    validDays = mkOption {
      type = types.ints.positive;
      default = 30;
      description = "Days for which the certificate is valid. A third of them after its issue, the service asks for the next, so an outage of the authority can last the rest.";
    };
  };
}
