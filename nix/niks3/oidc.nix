{
  cfg,
  credentials,
  idr-lib,
  lib,
  pkgs,
}: let
  providers = cfg.providers or {};
  # Provider names are free text, credential names are not.
  credential = name: field: "oidc-${builtins.substring 0 16 (builtins.hashString "sha256" name)}-${field}";
  secretsOf = lib.filterAttrs (_: idr-lib.isSecret);
in {
  option = lib.mkOption {
    type =
      lib.types.attrsOf
      (idr-lib.types.jsonMergedBy {
        key = _: null;
        atomTypes = [idr-lib.types.settingsSecret];
      }).json;
    default = {};
    example = lib.literalExpression ''
      {
        providers.team = {
          issuer = "https://auth.example.com";
          jwks_url = "https://auth.example.com/jwks.json";
          audience = "cache";
          rules = [
            {
              bound_claims.groups = ["cache-readers"];
              scopes = ["read"];
            }
          ];
        };
      }
    '';
    description = ''
      niks3's OIDC configuration file, as a Nix attribute set with upstream's
      field names. A provider's `ca_file`, which checks the issuer's
      certificate, and `bearer_token_file`, which the server presents when it
      fetches the issuer's keys, also take a secret.
    '';
  };
  # niks3 refuses a file without providers, so the server gets none then.
  enabled = providers != {};
  # As niks3 reads the rules: a provider without rules is one rule, of its
  # own scopes or of write alone.
  grantsRead = lib.any (provider: let
    listed = field: default:
      if lib.isList (provider.${field} or null) && provider.${field} != []
      then provider.${field}
      else default;
  in
    lib.any (rule: lib.isAttrs rule && lib.isList (rule.scopes or null) && builtins.elem "read" rule.scopes) (listed "rules" [{scopes = listed "scopes" ["write"];}]))
  (lib.filter lib.isAttrs (lib.attrValues providers));
  secrets = lib.concatMapAttrs (name: provider:
    lib.mapAttrs' (field: lib.nameValuePair (credential name field)) (secretsOf provider))
  providers;
  file = pkgs.writeText "niks3-oidc.json" (builtins.toJSON (cfg
    // lib.optionalAttrs (cfg ? providers) {
      providers = lib.mapAttrs (name: provider:
        provider // lib.mapAttrs (field: _: "${credentials}/${credential name field}") (secretsOf provider))
      providers;
    }));
}
