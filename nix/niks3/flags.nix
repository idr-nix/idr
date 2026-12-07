# The flags of a niks3 command as a Nix attribute set, named as upstream names
# them. A secret among the values reaches the unit that runs the command as a
# systemd credential, and the flag gets the credential's path. A command that
# reads a file again while it runs, as for a token that is renewed, gets the
# secret's own file instead, which its unit reads with the secret's group.
{
  lib,
  idr-lib,
}: let
  inherit (lib) types;
  value = types.oneOf [
    types.bool
    types.int
    types.float
    (types.coercedTo types.path (path: "${path}") types.str)
    idr-lib.types.secret
  ];
in {
  type = types.attrsOf (types.nullOr (types.either value (types.listOf value)));

  render = unit: flags: let
    entries = lib.concatLists (lib.mapAttrsToList (name: given:
      lib.imap0 (index: item: {
        inherit name item;
        credential = name + lib.optionalString (lib.isList given) "-${toString index}";
      }) (lib.toList given))
    (lib.filterAttrs (_: given: given != null) flags));
    secrets = lib.filter (entry: idr-lib.isSecret entry.item) entries;
    argument = own: entry:
      if idr-lib.isSecret entry.item
      then
        if own
        then toString entry.item.path
        else "/run/credentials/${unit}.service/${entry.credential}"
      else if lib.isBool entry.item
      then lib.boolToString entry.item
      else toString entry.item;
    args = own: map (entry: "--${entry.name}=${argument own entry}") entries;
  in {
    args = args false;
    ownArgs = args true;
    groups = lib.unique (map (entry: entry.item.group) secrets);
    secrets = map (entry: entry.item) secrets;
    credentials = map (entry: "${entry.credential}:${toString entry.item.path}") secrets;
    restarts = lib.unique (map (entry: entry.item.restartTarget) secrets);
  };
}
