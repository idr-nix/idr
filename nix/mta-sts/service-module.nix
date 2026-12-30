top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  validName = name:
    lib.stringLength name
    <= 253
    && lib.all (label: builtins.match "[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?" label != null) (lib.splitString "." name);
  policies = config.idr.mta-sts;
in {
  _class = "service";
  key = toString ./service-module.nix;

  options.idr.mta-sts = mkOption {
    default = {};
    description = "Inbound MTA-STS policies by recipient domain, without a trailing dot. The HTTPS ingress and DNS owner each import their part.";
    type = types.attrsOf (types.submodule ({
      name,
      config,
      ...
    }: let
      domain = lib.toLower name;
      host = "mta-sts.${domain}";
      # MX order has no significance in the policy. Keep the ID stable
      # when the same patterns are supplied in a different order.
      mx = lib.sort builtins.lessThan (lib.uniqueStrings (map lib.toLower config.mx));
      body = lib.concatStringsSep "\r\n" (
        ["version: STSv1" "mode: ${config.mode}"]
        ++ map (pattern: "mx: ${pattern}") mx
        ++ ["max_age: ${toString config.maxAge}" ""]
      );
      id = top.idr-lib.shortHash 32 body;
    in {
      options = {
        mx = mkOption {
          type = types.listOf types.nonEmptyStr;
          default = [];
          description = "Permitted MX hostnames without trailing dots. A leading *. matches one label. Leave empty only in none mode.";
        };
        mode = mkOption {
          type = types.enum ["testing" "enforce" "none"];
          default = "testing";
          description = "How senders handle failures of MX or STARTTLS validation. Use none to withdraw an existing policy.";
        };
        maxAge = mkOption {
          type = types.ints.between 0 31557600;
          default = 86400;
          description = "Seconds a sending server may cache this policy after fetching it.";
        };
        ttl = mkOption {
          type = types.ints.u32;
          default = 300;
          description = "DNS TTL of the policy identifier in seconds.";
        };
        virtualHost = mkOption {
          type = types.raw;
          readOnly = true;
          description = "Envoy virtual host for an existing HTTPS route table serving mta-sts.<domain>.";
        };
        rrsets = mkOption {
          type = types.raw;
          readOnly = true;
          description = "PowerDNS zone rrsets declaration owning the entire TXT set of _mta-sts.<domain>.";
        };
      };

      config = {
        virtualHost = {
          name = host;
          domains = [host "${host}:443"];
          routes = [
            {
              match = {
                path = "/.well-known/mta-sts.txt";
                headers = [
                  {
                    name = ":method";
                    string_match.exact = "GET";
                  }
                ];
              };
              direct_response = {
                status = 200;
                body.inline_string = body;
              };
              response_headers_to_add = [
                {
                  header = {
                    key = "content-type";
                    value = "text/plain";
                  };
                  append_action = "OVERWRITE_IF_EXISTS_OR_ADD";
                }
              ];
            }
          ];
        };
        # Additive imports would retain the previous ID. Senders discard
        # the policy when more than one MTA-STS record is present.
        rrsets."_mta-sts.${domain}.".TXT = {
          mode = "authoritative";
          inherit (config) ttl;
          records = [(builtins.toJSON "v=STSv1; id=${id}")];
        };
      };
    }));
  };

  config.assertions =
    [
      {
        assertion = lib.allUnique (map lib.toLower (lib.attrNames policies));
        message = "Declare each MTA-STS recipient domain only once, including case variants.";
      }
    ]
    ++ lib.mapAttrsToList (domain: policy: {
      assertion =
        validName domain
        && lib.stringLength "_mta-sts.${domain}" <= 253
        && (policy.mode == "none" || policy.mx != [])
        && lib.all (pattern: lib.stringLength pattern <= 253 && validName (lib.removePrefix "*." pattern)) policy.mx;
      message = "Use DNS names without trailing dots in idr.mta-sts.${domain}. Give testing and enforce at least one MX hostname. Only the first label of a pattern may be *.";
    })
    policies;
}
