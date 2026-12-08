# Native strongSwan settings can contain arbitrarily nested sections.
{lib}: let
  inherit (lib) types;
  scalar = types.oneOf [types.str types.int types.bool];
  setting =
    (types.oneOf [scalar (types.listOf scalar) (types.attrsOf setting)])
    // {
      description = "strongSwan scalar, comma-separated list or nested section";
      descriptionClass = "noun";
      getSubOptions = _: {};
      getSubModules = null;
    };
  string = x:
    if builtins.isBool x
    then lib.boolToYesNo x
    else toString x;
  value = x:
    if builtins.isList x
    then lib.concatMapStringsSep ", " string x
    else string x;
  key = name:
    if builtins.match "[^#{}:.,=\"[:space:][:cntrl:]]+" name != null
    then name
    else throw "Invalid strongSwan section or setting name: ${name}";
  quote = x: "\"" + lib.replaceStrings ["\\" "\"" "\n" "\r"] ["\\\\" "\\\"" "\\n" "\\r"] x + "\"";
  render = tree:
    lib.concatStrings (lib.mapAttrsToList (name: x:
      if builtins.isAttrs x
      then "${key name} {\n${render x}}\n"
      else "${key name} = ${quote (value x)}\n")
    tree);
in {
  inherit render string;
  type = types.attrsOf setting;
}
