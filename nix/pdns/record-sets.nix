{lib}: let
  inherit (lib) mkOption types;
  ttl = mkOption {
    type = types.ints.u32;
    default = 300;
    description = "Time to live of the record set in seconds.";
  };
  record = types.submodule {
    options = {
      inherit ttl;
      name = mkOption {
        type = types.nonEmptyStr;
        description = "Absolute owner name with its trailing dot.";
      };
      type = mkOption {
        type = types.nonEmptyStr;
        description = "DNS record type, such as A, MX or TXT.";
      };
      records = mkOption {
        type = types.nonEmptyListOf types.nonEmptyStr;
        description = "Public record contents in DNS presentation format.";
      };
    };
  };
  rrset = types.submodule {
    options = {
      inherit ttl;
      mode = mkOption {
        type = types.enum ["observe" "additive" "authoritative" "retire"];
        default = "additive";
        description = ''
          Observe checks for drift. Additive fills in missing values, authoritative
          replaces the whole set, and retire removes it. Omission stops management.
        '';
      };
      records = mkOption {
        type = types.uniq (types.listOf types.nonEmptyStr);
        default = [];
        description = "Record contents in PowerDNS presentation format. Leave empty only to retire the set.";
      };
    };
  };

  absolute = wildcard: name: let
    pattern = lib.optionalString wildcard "([*][.])?" + "([a-zA-Z0-9_/-]{1,63}[.])*";
  in
    if name == "." || (name != "" && builtins.stringLength name <= 254 && builtins.match pattern name != null)
    then lib.toLower name
    else throw "Expected an absolute DNS name ending in a dot, got '${name}'.";
  fqdn = absolute false;
  # Numeric aliases can address an already managed set under another name.
  mnemonic = value: let
    type = lib.toUpper value;
  in
    if builtins.match "[A-Z][A-Z0-9-]*" type != null && !(lib.hasPrefix "TYPE" type)
    then type
    else throw "Use a DNS record type mnemonic instead of '${value}'.";
  merge = name: type: sets: let
    inherit (builtins.head sets) ttl mode;
    label = "PowerDNS record set ${name} ${type}";
  in
    if builtins.length sets > 1 && lib.any (s: s.mode != "additive") sets
    then throw "${label} has multiple owners. Only additive declarations may share a set."
    else if lib.any (s: s.ttl != ttl) sets
    then throw "${label} has conflicting TTLs."
    else if lib.any (s: (s.records == []) != (s.mode == "retire")) sets
    then throw "${label} must have records unless retired, and no records when retired."
    else {
      inherit ttl mode;
      records = lib.uniqueStrings (lib.concatMap (s: s.records) sets);
    };
in {
  inherit fqdn record;
  imports = mkOption {
    type = types.listOf record;
    default = [];
    description = "Selected application DNS records to add to this zone. Shared sets must agree on their TTL.";
  };
  rrsets = mkOption {
    type = types.attrsOf (types.attrsOf rrset);
    default = {};
    description = "Managed record sets by absolute owner name and record type.";
  };
  resolve = zoneName: zone: let
    domain = fqdn zoneName;
    direct = lib.concatLists (lib.mapAttrsToList (name: entries:
      lib.mapAttrsToList (type: entry: entry // {inherit name type;}) entries)
    zone.rrsets);
    sets = direct ++ map (r: r // {mode = "additive";}) zone.imports;
    byName = builtins.groupBy (s: absolute true s.name) sets;
  in
    lib.mapAttrs (name: entries:
      if domain == "." || name == domain || lib.hasSuffix ".${domain}" name
      then lib.mapAttrs (merge name) (builtins.groupBy (s: mnemonic s.type) entries)
      else throw "PowerDNS record '${name}' is outside zone '${domain}'.")
    byName;
}
