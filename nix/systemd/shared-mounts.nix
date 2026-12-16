top: {
  config,
  lib,
  pkgs,
  utils,
  ...
}: let
  inherit (lib) mkOption types;
  exe = lib.getExe (pkgs.callPackage ./mounts {});
  storage = import ./storage.nix {inherit top lib config;};
  dash = top.idr-lib.serviceUnitName;
  hash = value: builtins.substring 0 20 (builtins.hashString "sha256" (builtins.toJSON value));
  provider = types.strMatching "[a-zA-Z0-9@_.:-]+[.]service";
  account = types.strMatching "[a-zA-Z_][a-zA-Z0-9_.-]*";
  groupOptions = {
    source = mkOption {
      type = storage.path;
      description = "Host directory shared by the group. One participant must supply it.";
    };
    scope = mkOption {
      type = types.enum ["private" "host"];
      default = "private";
      description = "Where mounts made by bidirectional participants propagate. Both scopes receive host mounts.";
    };
    inherit (storage.requirements) requiredMount;
    requires = mkOption {
      type = types.listOf provider;
      default = [];
      description = "Additional storage services to start before the group, including the .service suffix.";
    };
    create = {
      enable = lib.mkEnableOption "creation and permission management of the source directory";
      user = mkOption {
        type = account;
        default = "root";
        description = "Owner of the managed source directory.";
      };
      group = mkOption {
        type = types.nullOr account;
        default = null;
        description = "Group of the managed source. With null, IDR creates a group per source and adds the participating units.";
      };
      mode = mkOption {
        type = types.strMatching "[0-7]{3,4}";
        default = "2770";
        description = "Octal mode applied to the source directory.";
      };
      defaultAcl = mkOption {
        type = types.bool;
        default = true;
        description = "Give owner and group full default POSIX ACL permissions, subject to the mode requested by the creator.";
      };
    };
  };
  unitOptions = {
    target = mkOption {
      type = types.nullOr storage.path;
      default = null;
      description = "Directory in this unit. Defaults to the source for the main unit and the main target for a helper.";
    };
    propagation = mkOption {
      type = types.enum ["receive" "bidirectional"];
      default = "receive";
      description = "Receive mount events, or also send them to the group.";
    };
    onChange = mkOption {
      type = types.enum ["none" "reload" "restart"];
      default = "none";
      description = "Action after a change to this unit's mount declaration.";
    };
  };
  # Keep the priority of each leaf across the modular service boundary.
  definition = option: lib.mkIf option.isDefined (lib.mkOverride (option.highestPrio or 1500) option.value);
  mountModule = {options, ...}: {
    options =
      groupOptions
      // unitOptions
      // {
        inherit (storage.requirements) allowExternalMount;
        units = mkOption {
          type = types.attrsOf (types.submodule {options = unitOptions;});
          default = {};
          description = "Additional service units that join this mount, keyed by relative name.";
        };
        shared = mkOption {
          internal = true;
          type = types.raw;
          description = "Group settings with their Nix priorities.";
        };
      };
    config.shared = lib.mapAttrs (key: _:
      if key == "create"
      then lib.mapAttrs (_: definition) options.create
      else definition options.${key})
    groupOptions;
  };
  serviceModule = {
    _class = "service";
    options.services = services;
    options.idr.sharedMounts = mkOption {
      type = types.attrsOf (types.submodule mountModule);
      default = {};
      description = "Mount groups shared by modular services on this machine.";
    };
  };
  services = mkOption {
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [serviceModule];
    });
  };
  declarations = top.idr-lib.concatMapServices (unit: service:
    lib.mapAttrsToList (name: mount: {
      inherit name unit mount;
      helpers = lib.attrNames service.systemd.services;
    })
    service.idr.sharedMounts)
  config.system.services;
  groups = lib.mapAttrs (name: members: let
    merged =
      (lib.evalModules {
        prefix = ["idr" "sharedMounts" name];
        modules = [{options = groupOptions;}] ++ map (m: {config = m.mount.shared;}) members;
      }).config;
    inherit (merged) source scope create;
    deps = storage.resolve source merged.requiredMount;
    membership =
      if create.enable && create.group == null
      then "idr-mount-${hash source}"
      else null;
  in {
    inherit source membership;
    key = hash [name source scope];
    private = scope == "private";
    providers = lib.unique (deps.units ++ merged.requires);
    filesystems = lib.genAttrs deps.filesystems (path: "${utils.escapeSystemdPath path}.mount");
    mounts = lib.unique (deps.mounts ++ deps.filesystems);
    create =
      if create.enable
      then {
        inherit (create) user mode defaultAcl;
        group =
          if membership == null
          then create.group
          else membership;
      }
      else null;
    inherit (deps) checks;
  }) (lib.groupBy (d: d.name) declarations);
  cwd = unit: config.systemd.services.${unit}.serviceConfig.WorkingDirectory or "-";
  # DynamicUser exposes the private state directory through a symlink.
  # Resolve only aliases that systemd itself installs for this unit.
  stateTarget = unit: target: let
    dirs = storage.stateDirectories (config.systemd.services.${unit} or {serviceConfig = {};});
    inside = lib.findFirst (dir: storage.within dir.public target) null dirs;
  in
    if inside == null
    then target
    else inside.host + lib.removePrefix inside.public target;
  participants = lib.concatMap (d: let
    group = groups.${d.name};
    mainTarget =
      if d.mount.target == null
      then group.source
      else d.mount.target;
    view = helper: settings: let
      unit = dash d.unit helper;
      requested =
        if settings.target == null
        then mainTarget
        else settings.target;
      target = stateTarget unit requested;
    in {
      inherit unit target;
      exists = lib.elem helper d.helpers;
      spec =
        removeAttrs group ["checks"]
        // {
          receive = settings.propagation == "receive";
          working = storage.within target (stateTarget unit (lib.removePrefix "-" (cwd unit)));
          inherit (settings) onChange;
        };
    };
  in
    [(view "" d.mount)] ++ lib.mapAttrsToList view d.mount.units)
  declarations;
  byUnit = lib.groupBy (p: p.unit) participants;
  enabled = name: storage.enabled "${name}.service";
  live = lib.filterAttrs (name: _: enabled name) byUnit;
  plan = lib.mapAttrs' (name: ps: lib.nameValuePair "${name}.service" (lib.listToAttrs (map (p: lib.nameValuePair p.target p.spec) ps))) live;
  inventory = pkgs.writeText "idr-shared-mounts.json" (builtins.toJSON plan);
  providers = ps: lib.unique (lib.concatMap (p: p.spec.providers) ps);
  memberships = ps: lib.unique (lib.filter (x: x != null) (map (p: p.spec.membership) ps));
  dedicated = top.idr-lib.concatMapServices (_: service:
    lib.concatLists (lib.mapAttrsToList (name: dir: [dir.path] ++ lib.optional (service.idr.stateDirectories ? ${name}) service.idr.stateDirectories.${name}) service.idr.dataDirs))
  config.system.services;
  sources = lib.groupBy (g: g.source) (lib.attrValues groups);
  overlap = a: b: storage.within a.target b.target || storage.within b.target a.target;
  unitChecks = name: ps: let
    service = config.systemd.services.${name}.serviceConfig;
    families = lib.toList (service.RestrictAddressFamilies or []);
    tokens = lib.filter (v: v != "") (lib.concatMap (lib.splitString " ") families);
    denies = tokens != [] && lib.hasPrefix "~" (lib.head tokens);
    unix = lib.elem "AF_UNIX" (map (lib.removePrefix "~") tokens);
  in [
    {
      assertion = !lib.hasSuffix "@" name;
      message = "idr.sharedMounts: specify a concrete unit instead of the template ${name}.";
    }
    {
      assertion = lib.all (p: p.exists) ps;
      message = "idr.sharedMounts: no such modular service unit ${name}.";
    }
    {
      assertion = lib.all (p: lib.length (lib.filter (overlap p) ps) == 1) ps;
      message = "idr.sharedMounts: overlapping targets in ${name}.";
    }
    {
      assertion = !enabled name || tokens == [] || unix != denies;
      message = "idr.sharedMounts: ${name} needs AF_UNIX to request its mounts.";
    }
    {
      assertion = !enabled name || !lib.any (p: p.spec.onChange == "reload") ps || service ? ExecReload || service.Type or "" == "notify-reload";
      message = "idr.sharedMounts: ${name} requests reload but has no reload operation.";
    }
  ];
in {
  options.system.services = services;
  imports = [
    top.self.modules.nixos.private-groups
    (import ./mount-units.nix {inherit inventory byUnit live enabled providers memberships cwd storage exe;})
    (import ./drain.nix {
      inherit top plan exe storage;
      mountPlan = inventory;
    })
  ];
  config = {
    idr.systemd.mountConsumers = lib.mapAttrs (_: providers) (lib.filterAttrs (_: ps: providers ps != []) byUnit);
    # NixOS derives services from users.groups, so use the declarations
    # here. Only enabled units receive the supplementary group.
    idr.privateGroups = lib.concatLists (lib.mapAttrsToList (source: gs: let
      inherit (lib.head gs) membership;
    in
      lib.optional (membership != null) {
        name = membership;
        owner = "shared mount ${source}";
      })
    sources);
    assertions =
      lib.concatMap (d: groups.${d.name}.checks "idr.sharedMounts.${d.name} of ${d.unit}" d.mount.allowExternalMount) declarations
      ++ lib.concatLists (lib.mapAttrsToList unitChecks byUnit)
      ++ lib.mapAttrsToList (source: gs: {
        assertion = lib.length (lib.unique (map (g: g.create) gs)) == 1;
        message = "idr.sharedMounts: creation settings for ${source} disagree.";
      })
      sources
      ++ lib.mapAttrsToList (source: gs: {
        assertion = (lib.head gs).create == null || !lib.any (path: storage.within path source || storage.within source path) dedicated;
        message = "idr.sharedMounts: managed source ${source} overlaps a dedicated service data directory.";
      })
      sources;
  };
}
