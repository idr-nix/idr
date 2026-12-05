# The OIDC configuration of nix-grpc-daemon, from `idr.nix-grpc-store.oidc`:
# written as it is given, at every level, with paths in place of runtime
# file references. The checks are those that
# nix-grpc-daemon 1.0 makes when it reads the file, made at evaluation; the
# warnings name what it takes silently.
{lib}: {
  unit,
  settings,
  # The resolved files of a provider, by the provider's name.
  files,
}: let
  providers = lib.optionalAttrs (settings != null) settings.providers;
  allowInsecure = settings.allow_insecure or false == true;
  where = name: "idr.nix-grpc-store.oidc.providers.${name} of service ${unit}";
  text = value: lib.isString value && value != "";
  list = value:
    if lib.isList value
    then value
    else [];

  provider = name: p: let
    resolved = files name;
  in
    removeAttrs p (lib.attrNames resolved)
    // lib.filterAttrs (_: path: path != null) resolved;

  hasRules = p: p ? rules;
  # The rules as nix-grpc-daemon iterates them: a list's entries, or an
  # object's values.
  rulesOf = p:
    if lib.isAttrs p.rules
    then lib.attrValues p.rules
    else list p.rules;
  # Where a token's conditions are: the provider's rules, or the provider.
  holders = p:
    if hasRules p
    then lib.filter lib.isAttrs (rulesOf p)
    else [p];
  # The scopes that the tokens of a provider may have: those of its rules,
  # or its own, `write` when it has none.
  scopes = p:
    if hasRules p
    then lib.concatMap (rule: list (rule.scopes or [])) (holders p)
    else list (p.scopes or ["write"]);
  strings = value: lib.isList value && lib.all lib.isString value;
  insecure = url: text url && !(lib.hasPrefix "https://" url);
  # Providers whose issuer is known here, by issuer and audience.
  pairs = lib.groupBy (pair: builtins.toJSON [pair.issuer pair.audience]) (lib.mapAttrsToList (name: p: {
    inherit name;
    inherit (p) issuer audience;
  }) (lib.filterAttrs (_: p: text (p.issuer or null) && text (p.audience or null)) providers));
  shared = lib.filter (group: lib.length group > 1) (lib.attrValues pairs);
in {
  json = lib.optionalAttrs (settings != null) (settings // {providers = lib.mapAttrs provider providers;});

  inherit scopes;

  assertions =
    lib.optional (settings != null) {
      assertion = providers != {};
      message = "idr.nix-grpc-store.oidc of service ${unit} names no provider; set it to null to take no tokens.";
    }
    ++ lib.concatLists (lib.mapAttrsToList (name: p: [
        {
          assertion = text (p.audience or null);
          message = "${where name}: give audience, which tokens must carry.";
        }
        {
          assertion = text (p.issuer or null) || p.bearer_token_file != null;
          message = "${where name}: give issuer, or bearer_token_file for the daemon to read it from.";
        }
        {
          assertion = allowInsecure || !(insecure (p.issuer or null) || insecure (p.jwks_url or null));
          message = "${where name}: issuer and jwks_url are https:// addresses, unless oidc.allow_insecure is set.";
        }
        {
          assertion = !(hasRules p) || !(p ? bound_subject || p ? bound_claims || p ? scopes);
          message = "${where name}: with rules, the provider itself takes no bound_subject, bound_claims or scopes; put them in each rule.";
        }
        {
          assertion = !(hasRules p) || ((lib.isList p.rules || lib.isAttrs p.rules) && lib.all (rule: lib.isAttrs rule && list (rule.scopes or []) != []) (rulesOf p));
          message = "${where name}: every rule is an object with scopes, which are not empty.";
        }
        {
          assertion = hasRules p || !(p ? scopes) || list p.scopes != [];
          message = "${where name}: scopes must not be empty.";
        }
        {
          assertion = lib.all (scope: lib.elem scope ["read" "write" "admin"]) (scopes p);
          message = "${where name}: scopes are read, write or admin.";
        }
        {
          assertion = lib.all (holder: strings (holder.bound_subject or []) && lib.isAttrs (holder.bound_claims or {}) && lib.all strings (lib.attrValues (holder.bound_claims or {}))) (holders p);
          message = "${where name}: bound_subject is a list of strings, and bound_claims gives one for each claim.";
        }
      ])
      providers)
    ++ map (group: {
      assertion = false;
      message = "idr.nix-grpc-store.oidc of service ${unit}: providers ${lib.concatMapStringsSep " and " (pair: pair.name) group} have the same issuer and audience; a token could not tell them apart.";
    })
    shared;

  warnings = lib.concatLists (lib.mapAttrsToList (name: p:
    lib.optional (hasRules p && rulesOf p == [])
    "${where name}: rules is empty, so the provider refuses every token."
    ++ map (holder: "${where name}: ${
      if hasRules p
      then "a rule"
      else "the provider"
    } has no bound_subject or bound_claims, so every token of its issuer for its audience has ${lib.concatStringsSep "," (list (holder.scopes or ["write"]))} access.")
    (lib.filter (holder: list (holder.bound_subject or []) == [] && (holder.bound_claims or {}) == {}) (holders p))
    # nix-grpc-daemon takes bound_subject as the condition on sub, in place
    # of one in bound_claims.
    ++ lib.optional (lib.any (holder: list (holder.bound_subject or []) != [] && (holder.bound_claims or {}) ? sub) (holders p))
    "${where name}: a condition has both bound_subject and bound_claims.sub, of which nix-grpc-daemon keeps only bound_subject.")
  providers);
}
