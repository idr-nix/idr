# An identifier of what a secret source holds, without decrypting it. SOPS
# keeps the ciphertext of a value while other values or the recipients change,
# and renews it with the file's data key, as a rotation of machine keys does.
# In a format other than JSON or top-level YAML, any change of the file counts.
{lib}: let
  hash = value: builtins.substring 0 32 (builtins.hashString "sha256" (builtins.toJSON value));
  # A file that Nix builds cannot be read while evaluating. Its path already
  # names its content.
  built = path: builtins.isString path && builtins.hasContext path;
  stored = source: let
    text = builtins.readFile source.sopsFile;
    format =
      if source.format != null
      then source.format
      else if lib.hasSuffix ".json" (toString source.sopsFile)
      then "json"
      else "yaml";
    plain = lib.escapeRegex source.key;
    line = builtins.match "(.*\n)?${plain}: (ENC\\[[^]]*])\n.*" text;
    value =
      if format == "json"
      then lib.attrByPath (lib.splitString "/" source.key) null (builtins.fromJSON text)
      else if format == "yaml" && line != null
      then lib.last line
      else null;
  in
    if built source.sopsFile
    then builtins.unsafeDiscardStringContext source.sopsFile
    else if value != null
    then value
    else text;
  content = source:
    if source.sopsFile != null
    then [(stored source)]
    else if source.path != null
    then
      if built source.path
      then [(builtins.unsafeDiscardStringContext source.path)]
      else throw "Nix cannot see when ${source.path} changes. Set the generation of the Pod credential that uses it, and change it together with the file."
    else [
      (builtins.unsafeDiscardStringContext (toString source.exec))
      source.template
      (lib.mapAttrs (_: secret: content (secret.source or secret)) source.secrets)
    ];
in
  source: hash (content source)
