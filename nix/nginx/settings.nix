{
  lib,
  idr-lib,
}: let
  inherit (lib) types;
  singleton = name: lib.elem name ["events" "http" "mail" "stream"];
  named = name: lib.elem name ["location" "upstream" "map" "geo" "split_clients" "if" "limit_except" "charset_map"];
  metadata = {
    priority = types.int;
    _args = types.str;
    value = types.oneOf [types.bool types.number types.str types.path idr-lib.types.secret];
  };

  # An override on shorthand belongs to the argument. Applying it to the
  # surrounding set would discard other occurrences or their priorities.
  expand = wrap: defs: let
    walk = file: apply: value: let
      kind = value._type or null;
    in
      if kind == "merge"
      then lib.concatMap (walk file apply) value.contents
      else if kind == "if"
      then lib.optionals value.condition (walk file apply value.content)
      else if kind == "override"
      then walk file (lib.mkOverride value.priority) value.content
      else [
        {
          inherit file;
          value = apply value;
          remove = value == null;
          shorthand = !lib.isAttrs value || lib.isDerivation value || idr-lib.types.settingsSecret.check value;
        }
      ];
    entries = lib.concatMap (def: walk def.file lib.id def.value) defs;
    removed = entry: entry.remove;
  in
    # Null competes at the key where it was written, also against a
    # shorthand default. Let the module system report equal-priority ties.
    if wrap == null || (lib.any removed entries && lib.any removed (lib.modules.filterOverrides entries))
    then map (entry: {inherit (entry) file value;}) entries
    else
      map (entry: {
        inherit (entry) file;
        value =
          if entry.shorthand
          then wrap entry.value
          else entry.value;
      }) (lib.filter (entry: !entry.remove) entries);

  # At each level let the module system choose the definitions before
  # looking inside them. In particular, a forced set replaces a whole block.
  fields = {
    field,
    isStatement ? false,
  }:
    types.nullOr (lib.mkOptionType {
      name = "nginxSettings";
      description = "attribute set of Nginx statements";
      descriptionClass = "noun";
      check = lib.isAttrs;
      merge = loc: defs: let
        # An override on the entire settings option can itself contain
        # mkMerge or mkIf. Its outer priority has already won here.
        sets =
          if lib.any (def: def.value ? _type) defs
          then (lib.modules.mergeDefinitions loc types.raw defs).defsFinal
          else defs;
        results =
          lib.zipAttrsWith (key: entries: let
            spec = field key;
          in
            lib.modules.mergeDefinitions (loc ++ [key]) spec.type (expand (spec.wrap or null) entries))
          (map (def:
            lib.mapAttrs (_: value: {
              inherit (def) file;
              inherit value;
            })
            def.value)
          sets);
        merged =
          lib.mapAttrs (_: result: result.mergedValue)
          (lib.filterAttrs (_: result: result.isDefined && result.mergedValue != null && !(isStatement && result.mergedValue == {})) results);
      in
        # Explicit null drops the directive. A false condition on the
        # argument alone must not hide a block supplied by another module.
        if
          isStatement
          && results ? value
          && (
            if results.value.isDefined
            then results.value.mergedValue == null
            else removeAttrs merged ["priority"] == {}
          )
        then null
        else merged;
    });

  statementType = fields {
    isStatement = true;
    field = name:
      if metadata ? ${name}
      then {type = types.nullOr metadata.${name};}
      else occurrences;
  };
  occurrences = {
    wrap = value: {default.value = value;};
    type = fields {
      field = _: {
        wrap = value: {inherit value;};
        type = statementType;
      };
    };
  };

  # Add one underscore to spell a reserved name, even an already escaped one.
  reserved = lib.attrNames metadata ++ ["_type" "sopsFile"];
  unescape = name:
    if builtins.match "_+(${lib.concatStringsSep "|" reserved})" name != null
    then lib.removePrefix "_" name
    else name;
  argument = value:
    if lib.isBool value
    then
      (
        if value
        then "on"
        else "off"
      )
    else if lib.isFloat value
    then builtins.toJSON value
    else if lib.isPath value
    then "${value}"
    else if idr-lib.isSecret value
    then let
      path = toString value.path;
    in
      if builtins.match "[a-zA-Z0-9_./+:=-]+" path != null
      then path
      else builtins.toJSON path
    else toString value;

  render = root: indent: block: let
    statements = lib.concatLists (lib.mapAttrsToList (key: group: let
      name = unescape key;
      statement = id: node: let
        children = removeAttrs node (lib.attrNames metadata);
        nested = render false (indent + "  ") children;
        args = node._args or (lib.optionalString (named name) id);
        header = "${indent}${name}" + lib.optionalString (args != "") " ${args}";
      in {
        priority = node.priority or 1000;
        text =
          if name == ""
          then throw "An Nginx directive needs a name."
          else if node ? value
          then
            if children != {} || node ? _args || (root && singleton name)
            then throw "In idr.nginx.settings, ${name} cannot be both a directive with a value and a block."
            else "${indent}${name}${lib.optionalString (node.value != "") " ${argument node.value}"};\n"
          else "${header} {\n${nested.text}${indent}}\n";
        secrets =
          if node ? value
          then lib.optional (idr-lib.isSecret node.value) node.value
          else nested.secrets;
      };
    in
      if root && singleton name
      then [(statement "" group)]
      else lib.mapAttrsToList statement group)
    block);
    # The stable sort keeps the lexical order of mapAttrsToList for ties.
    ordered = lib.sort (a: b: a.priority < b.priority) statements;
  in {
    text = lib.concatMapStrings (s: s.text) ordered;
    secrets = lib.concatMap (s: s.secrets) statements;
  };
in {
  type = fields {
    field = name:
      if singleton name
      then {type = statementType;}
      else occurrences;
  };
  generate = settings:
    render true "" (
      if settings == null
      then {}
      else settings
    );
}
