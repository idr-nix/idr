# LiveKit reads some credentials (TURN, TLS, key_file) as files. An
# arbitrary API key ID may itself end in _file.
{
  top,
  lib,
  pkgs,
  name,
  unit,
  settings,
}: let
  inherit (top.idr-lib) isSecret;
  prepare = field: value:
    if isSecret value && lib.hasSuffix "_file" field
    then let
      credential = "file-${top.idr-lib.shortHash 16 (toString value.path)}";
    in {
      value = "/run/credentials/${unit}.service/${credential}";
      files = [
        {
          inherit credential;
          secret = value;
        }
      ];
    }
    else if lib.isList value
    then let
      entries = map (prepare field) value;
    in {
      value = map (entry: entry.value) entries;
      files = lib.concatMap (entry: entry.files) entries;
    }
    else if lib.isAttrs value && !(value ? outPath) && !(isSecret value) && field != "keys"
    then let
      entries = lib.mapAttrs prepare value;
    in {
      value = lib.mapAttrs (_: entry: entry.value) entries;
      files = lib.concatMap (entry: entry.files) (lib.attrValues entries);
    }
    else {
      inherit value;
      files = [];
    };
  prepared = prepare "" settings;
  files = lib.unique prepared.files;
  secrets = map (entry: entry.secret) files;
  rendered = top.idr-lib.secretSettings {
    inherit pkgs name;
    settings = prepared.value;
  };
in
  rendered
  // {
    secrets = rendered.secrets ++ secrets;
    restartTargets = rendered.restartTargets ++ map (secret: secret.restartTarget) secrets;
    credentials = rendered.credentials ++ map (entry: "${entry.credential}:${entry.secret.path}") files;
  }
