lib: settings: let
  auth = settings.global.authorization or {};
  name = "idr.temporal.settings.global.authorization";
  sources = auth.jwtKeyProvider.keySourceURIs or [];
  uri = value: lib.isString value && builtins.match "https?://[^/[:space:]]+(/[^[:space:]]*)?" value != null;
  defaultPlugin = value: lib.isString value && lib.toLower value == "default";
in
  if removeAttrs auth ["authorizer" "claimMapper"] == {} && (auth.authorizer or "") == "" && (auth.claimMapper or "") == ""
  then settings
  else
    assert lib.assertMsg (lib.isList sources && sources != [] && lib.all uri sources)
    "Set ${name}.jwtKeyProvider.keySourceURIs to the issuer's HTTP or HTTPS signing key URLs.";
    assert lib.assertMsg (lib.isString (auth.audience or null) && lib.trim auth.audience != "")
    "Set ${name}.audience to the audience for Temporal API tokens.";
    # Temporal's no-op claim mapper grants system admin even when the
    # default authorizer is enabled. Select the two plugins together.
    assert lib.assertMsg (defaultPlugin (auth.authorizer or "default") && defaultPlugin (auth.claimMapper or "default"))
    "Use the default authorizer and claimMapper together in ${name}.";
      lib.recursiveUpdate {
        global.authorization = {
          authorizer = "default";
          claimMapper = "default";
          jwtKeyProvider.refreshInterval = "1m";
        };
      }
      settings
