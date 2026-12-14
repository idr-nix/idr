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
      lib.optional ((name == "" || datasets.${name}.type == "zfs_fs")
        && (props name).canmount or "on" != "off"
        && lib.hasPrefix "/" (location name)) (location name))
    ([""] ++ lib.attrNames datasets);
  known =
    map (fs: fs.mountPoint) (lib.attrValues config.fileSystems)
    ++ map (m: m.where) (lib.filter (m: m.enable) config.systemd.mounts)
    ++ lib.concatLists (lib.mapAttrsToList native (config.disko.devices.zpool or {}));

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
in {
  inherit within path escape unitPath resolve enabled;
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
