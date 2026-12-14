# Filesystem discovery is independent of the service that uses a path.
{
  top,
  config,
  lib,
}: let
  inherit (lib) mkOption types;
  dash = top.idr-lib.serviceUnitName;
  normal = path:
    builtins.match "[ -~]+" (toString path)
    != null
    && !(lib.hasInfix "$" (toString path))
    && lib.all (part: part != "" && part != "." && part != "..") (lib.tail (lib.splitString "/" (toString path)))
    && !(lib.hasPrefix "${builtins.storeDir}/" "${toString path}/");
  path =
    types.addCheck types.externalPath normal
    // {description = "absolute path in printable ASCII outside the Nix store, without dollar signs, dot components, empty components or a trailing slash";};
  within = outer: inner: outer == inner || lib.hasPrefix "${outer}/" inner;
  escape = lib.replaceStrings ["%"] ["%%"];
  unitPath = p: ''"${lib.escape ["\\" "\""] (escape p)}"'';

  # A native child inherits its nearest ancestor's mountpoint, even if
  # that ancestor has canmount=off. Legacy mounts are in fileSystems.
  native = pool: zpool: let
    datasets =
      lib.mapAttrs' (key: dataset: lib.nameValuePair (dataset.name or key) dataset)
      (removeAttrs zpool.datasets ["__root"]);
    props = name:
      if name == ""
      then zpool.rootFsOptions
      else datasets.${name}.options or {};
    # Creating a nested dataset also creates missing parents, inheriting
    # the mountpoint of their nearest configured ancestor.
    ancestors = name: [name] ++ lib.optionals (lib.hasInfix "/" name) (ancestors (dirOf name));
    location = name: let
      declared =
        (props
          name).mountpoint or (
          if name == ""
          then zpool.mountpoint or null
          else datasets.${name}.mountpoint or null
        );
      parent = location (
        if lib.hasInfix "/" name
        then dirOf name
        else ""
      );
    in
      if declared != null
      then declared
      else if name == ""
      then
        if zpool.rootFsOptions.canmount or "on" == "off"
        then "none"
        else "/${zpool.name or pool}"
      else if lib.hasPrefix "/" parent
      then "${lib.removeSuffix "/" parent}/${baseNameOf name}"
      else parent;
  in
    lib.concatMap (name:
      lib.optional ((datasets.${name}.type or "zfs_fs" == "zfs_fs")
        && (props name).canmount or "on" != "off"
        && lib.hasPrefix "/" (location name)) {
        where = location name;
        pool = zpool.name or pool;
        dataset = name;
      })
    ([""] ++ lib.unique (lib.concatMap ancestors (lib.attrNames datasets)));
  filesystems = lib.groupBy (fs: fs.where) (
    map (fs: {
      where = fs.mountPoint;
      inherit (fs) device fsType options;
    }) (lib.attrValues config.fileSystems)
    ++ map (m: {
      inherit (m) where what type options mountConfig;
    }) (lib.filter (m: m.enable) config.systemd.mounts)
  );
  systemMounts = lib.attrNames filesystems;
  # Native datasets participate in storage identity but have no .mount
  # unit to request when a consumer starts.
  datasets = lib.groupBy (fs: fs.where) (lib.concatLists (lib.mapAttrsToList native (config.disko.devices.zpool or {})));
  backing = lib.zipAttrsWith (_: lib.concatLists) [filesystems datasets];
  known = lib.attrNames backing;
  directoryNames = value:
    map (entry: lib.head (lib.splitString ":" entry))
    (lib.filter (entry: entry != "") (lib.concatMap (lib.splitString " ") (lib.toList value)));

  declarations = owner:
    lib.mapAttrsToList (point: p: {
      inherit point;
      unit =
        if p.external
        then null
        else if owner == null
        then p.unit
        else "${dash owner (
          if p.unit == null
          then ""
          else p.unit
        )}.service";
      valid =
        if p.external
        then p.unit == null
        else owner != null || p.unit != null;
    });
  registered =
    declarations null config.idr.mountProviders
    ++ top.idr-lib.concatMapServices (name: service: declarations name service.idr.mountProviders) config.system.services;
  providers = lib.groupBy (p: p.point) registered;
  enabled = unit: let
    name = lib.removeSuffix ".service" unit;
    template = (lib.head (lib.splitString "@" name)) + "@";
    services = config.systemd.services;
  in
    services.${name}.enable or (lib.hasInfix "@" name && services.${template}.enable or false);
  resolve = source: required: let
    points = lib.filter (point: within point source) (lib.attrNames providers);
    units = lib.unique (lib.filter (x: x != null) (map (p: (lib.head providers.${p}).unit) points));
    expected =
      if required == true
      then source
      else required;
  in {
    inherit units;
    filesystems = lib.unique (lib.filter (point: within point source) systemMounts);
    mounts = lib.unique (points ++ lib.optional (expected != null) expected);
    checks = label: allowExternal: [
      {
        assertion = expected == null || within expected source;
        message = "${label}.requiredMount must be its path or an ancestor.";
      }
      {
        assertion = expected == null || allowExternal || providers ? ${expected} || lib.elem expected known;
        message = "${label}.requiredMount has no declared mount at ${toString expected}. Register an idr.mountProviders entry or set allowExternalMount for external storage.";
      }
    ];
  };
  stateDirectories = unit: let
    service = unit.serviceConfig;
    base =
      if lib.elem (service.DynamicUser or false) [true "yes"]
      then "/var/lib/private"
      else "/var/lib";
  in
    map (name: {
      host = "${base}/${name}";
      public = "/var/lib/${name}";
    })
    (directoryNames (service.StateDirectory or []));
  # Services with a data directory, nested ones included, with their units.
  placed = top.idr-lib.concatMapServices (unit: service:
    lib.mapAttrsToList (name: directory: {
      inherit unit name;
      dataDir = directory.path;
      stateDirectory = service.idr.stateDirectories.${name} or null;
      inherit (directory) allowExternalMount;
      deps = resolve directory.path directory.requiredMount;
      units = map (dash unit) (lib.attrNames service.systemd.services);
    })
    service.idr.dataDirs)
  config.system.services;
  mounted = lib.filter (entry: entry.stateDirectory != null) placed;
  byUnit = lib.zipAttrs (map (entry: lib.genAttrs entry.units (_: entry)) mounted);
  keeps = entry: unit: lib.any (dir: dir.host == entry.stateDirectory) (stateDirectories unit);
in {
  dataSource = directory: "${directory}/data";
  inherit stateDirectories placed mounted byUnit keeps;
  runtimeDirectories = unit: map (name: "/run/${name}") (directoryNames (unit.serviceConfig.RuntimeDirectory or []));
  inherit within path escape unitPath resolve enabled backing;
  parents = lib.groupBy (p: p.unit) (map (p: let
    path = dirOf p.point;
    deps = resolve path null;
  in {
    inherit (p) unit;
    inherit path;
    mounts = lib.filter (point: (lib.head providers.${point}).unit != p.unit) deps.mounts;
    units = lib.remove p.unit deps.units;
  }) (lib.filter (p: p.unit != null) registered));
  providerOption = local:
    mkOption {
      default = {};
      description = "Filesystems supplied outside normal mount units, keyed by absolute host mount point.";
      type = types.attrsOf (types.submodule {
        options = {
          external = lib.mkEnableOption "verification of an externally managed mount without starting a provider";
          unit = mkOption {
            type = types.nullOr (types.strMatching (
              if local
              then "[a-zA-Z0-9@_.:-]+"
              else "[a-zA-Z0-9@_.:-]+[.]service"
            ));
            default = null;
            description =
              if local
              then "Helper name relative to this modular service. Omit for its main unit."
              else "Systemd service that mounts the filesystem, including .service. Omit for an external mount.";
          };
        };
      });
    };
  requirements = {
    requiredMount = mkOption {
      type = types.nullOr (types.either (types.enum [true]) path);
      default = null;
      description = "Require a mount before directory preparation. Use true for the directory itself or specify the absolute mount point of a containing filesystem.";
    };
    allowExternalMount = lib.mkEnableOption "runtime-only verification of an undeclared required mount for this consumer";
  };
  assertions =
    lib.mapAttrsToList (point: ps: {
      assertion = path.check point && lib.all (p: p.valid) ps && lib.length (lib.unique (map (p: p.unit) ps)) == 1;
      message = "idr.mountProviders.${point} must identify one service or an external mount at a normal absolute path.";
    })
    providers;
}
