# Types and helpers that the Ceph service modules share.
{lib}: let
  inherit (lib) types;
in rec {
  meshId = types.strMatching "[0-9a-f]{12}";
  # Names of daemons, which become parts of unit names, paths and entities.
  daemonId = "[A-Za-z0-9][A-Za-z0-9_-]{0,39}";
  osdId = "0|[1-9][0-9]{0,5}";
  # A cephx entity, as `client.app` or `osd.0`.
  entity = types.strMatching "(mon|mgr|osd|mds|client)\\.[A-Za-z0-9][A-Za-z0-9._-]{0,62}";

  # A value of ceph.conf or of the monitors' central configuration.
  scalar = types.oneOf [types.bool types.int types.float types.str];
  value = types.nullOr (types.either scalar (types.listOf scalar));
  # Sections as in ceph.conf: `global`, a daemon type, or one daemon.
  sections = types.attrsOf (types.attrsOf value);

  # Sections whose options are secrets, each as `{secret = source;}` or
  # `{secretFile = source;}`.
  secretSections = sourceType:
    types.attrsOf (types.attrsOf (types.addCheck (types.lazyAttrsOf sourceType)
        (v: lib.attrNames v == ["secret"] || lib.attrNames v == ["secretFile"])));

  render = v:
    if lib.isBool v
    then lib.boolToString v
    else if lib.isList v
    then lib.concatMapStringsSep "," render v
    else toString v;

  # ceph.conf, without the options that are null.
  toConf = settings:
    lib.concatStrings (lib.mapAttrsToList (section: options: let
      set = lib.filterAttrs (_: v: v != null) options;
    in
      lib.optionalString (set != {}) ("[${section}]\n" + lib.concatStrings (lib.mapAttrsToList (name: v: "${name} = ${render v}\n") set) + "\n"))
    settings);

  # No line of ceph.conf may come from a value.
  singleLine = settings:
    lib.all (options: lib.all (v: !(lib.hasInfix "\n" (render v))) (lib.attrValues (lib.filterAttrs (_: v: v != null) options))) (lib.attrValues settings)
    && lib.all (section: builtins.match "[A-Za-z0-9._ /:-]+" section != null) (lib.attrNames settings)
    && lib.all (options: lib.all (name: builtins.match "[A-Za-z0-9_ /.:-]+" name != null) (lib.attrNames options)) (lib.attrValues settings);

  # Ceph's own capabilities of daemons, by the entity's type.
  daemonCaps = {
    mgr = {
      mon = "allow profile mgr";
      osd = "allow *";
      mds = "allow *";
    };
    # An OSD also asks whether the cluster can do without it, before its
    # machine restarts it.
    osd = {
      mon = "allow profile osd";
      mgr = "allow profile osd, allow command 'osd ok-to-stop'";
      osd = "allow *";
    };
    mds = {
      mon = "allow profile mds";
      mgr = "allow profile mds";
      osd = "allow rwx";
      mds = "allow";
    };
  };
  entityType = name: lib.head (lib.splitString "." name);

  # A keyring of one entity, as a secret made from the secret of its key.
  keyring = name: key: {
    secrets.KEY = key;
    template = "[${name}]\n\tkey = $KEY\n";
  };

  # A size as `20G`, in bytes.
  bytes = size: let
    parts = builtins.match "([0-9]+)([MGT])" size;
    unit =
      {
        M = 1048576;
        G = 1073741824;
        T = 1099511627776;
      }
      .${
        lib.elemAt parts 1
      };
  in
    lib.toInt (lib.head parts) * unit;

  # An OSD's UUID, from the cluster's and its ID, unless it is given.
  osdUuid = fsid: id: let
    hash = builtins.hashString "sha256" "idr-ceph-osd ${fsid} ${id}";
    part = from: length: builtins.substring from length hash;
  in "${part 0 8}-${part 8 4}-4${part 13 3}-8${part 17 3}-${part 20 12}";
}
