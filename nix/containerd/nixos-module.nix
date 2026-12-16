top: {
  config,
  lib,
  options,
  ...
}: let
  runtimes = top.idr-lib.concatMapServices (_: service:
    lib.optional (service ? idr.containerd) service)
  config.system.services;
  # Impermanence contributes mounts, which systemd.services depends on.
  roots = map (s: s.idr.containerd.paths.root) (lib.filter (s: !(s.idr.dataDirs ? default)) runtimes);
  impermanent = config.idr.preset.impermanence.enable or false;
  storage = import ../systemd/storage.nix {inherit top config lib;};
  snapshotter = lib.hasPrefix "io.containerd.snapshotter.";
  configuredRoots = c:
    lib.filterAttrs (id: plugin:
      snapshotter id && (plugin.root_path or "") != "" && !(lib.elem id (c.settings.disabled_plugins or [])))
    c.settings.plugins;
  # A snapshotter can keep both its database and all layers outside
  # StateDirectory. Never put an automatic bind over a user's own mount.
  services = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submoduleWith {
      class = "service";
      modules = [
        ({
          config,
          options,
          ...
        }: let
          c = config.idr.containerd;
          # A custom shared mount has its own provider and drain guard.
          # The runtime's own volatile state is never a snapshot volume.
          shared =
            lib.filter (path: path != null && path != "/run/netns")
            (map (m: m.target) (lib.attrValues config.idr.sharedMounts));
          overrides = configuredRoots c;
          configured = map (plugin: plugin.root_path) (lib.attrValues overrides);
          sharedPath = path: lib.any (root: storage.within root path) shared;
          local = lib.filter (path: !sharedPath path) configured;
          external = lib.filter (path: !storage.within c.paths.root path) local;
          # StateDirectory already depends on its ancestors. A separate
          # volume below it can hold a snapshotter even without root_path.
          nested = lib.hasPrefix "${c.paths.root}/";
          snapshotVolume = mount: let
            id = lib.head (lib.splitString "/" (lib.removePrefix "${c.paths.root}/" mount));
          in
            !sharedPath mount
            && (
              lib.any (root: storage.within root mount) local
              || (nested mount && snapshotter id && !(overrides ? ${id}) && !lib.elem id (c.settings.disabled_plugins or []))
            );
          backing = lib.filterAttrs (mount: _:
            snapshotVolume mount
            || lib.any (storage.within mount) external
            || (nested mount && lib.any (storage.within mount) local))
          storage.backing;
          mounts = lib.attrNames backing;
          # Check the filesystem holding each root and every volume below
          # it. A volatile ancestor can itself contain a persistent mount.
          persistent = path: let
            parents = lib.filter (mount: storage.within mount path) mounts;
            nearest = lib.foldl' (a: b:
              if builtins.stringLength a > builtins.stringLength b
              then a
              else b) ""
            parents;
          in
            if nearest == ""
            then storage.within c.paths.root path
            else !lib.any (fs: lib.elem (fs.fsType or (fs.type or "")) ["tmpfs" "ramfs"]) backing.${nearest};
        in {
          options.services = services;
          config = lib.optionalAttrs (options ? idr.containerd) {
            assertions =
              map (path: {
                assertion = storage.path.check path;
                message = "containerd ${config.systemd.unitName}: use an absolute snapshotter root_path.";
              })
              configured
              ++ map (path: {
                assertion = persistent path;
                message = "containerd ${config.systemd.unitName}: on Impermanence, keep ${path} on persistent storage under ${c.paths.root}, a declared persistent mount or environment.persistence.";
              })
              (lib.optionals impermanent (lib.unique (local ++ lib.filter snapshotVolume mounts)));
            idr.drain.triggers = lib.optional (mounts != []) (builtins.toJSON backing);
            systemd.service.unitConfig = lib.mkIf (external != [] || mounts != []) {
              RequiresMountsFor = map storage.unitPath (lib.unique (external ++ mounts));
              AssertPathIsMountPoint = lib.mkIf (mounts != []) (map storage.escape mounts);
            };
          };
        })
      ];
    });
  };
  enabled = lib.filter (s: config.systemd.services.${s.systemd.unitName}.enable) runtimes;
  # A shared mount's source may be supplied by another participant. Resolve
  # just this leaf with the priorities retained by idr.sharedMounts.
  sharedSources =
    lib.mapAttrs (name: values:
      (lib.modules.mergeDefinitions ["idr" "sharedMounts" name "source"] storage.path
        (map (value: {
            file = "containerd";
            inherit value;
          })
          values)).mergedValue)
    (lib.zipAttrs (top.idr-lib.concatMapServices (_: s: [
        (lib.mapAttrs (_: m: m.shared.source) (s.idr.sharedMounts or {}))
      ])
      config.system.services));
  canonical = path:
    if lib.hasPrefix "/var/run/" path
    then lib.removePrefix "/var" path
    else path;
  translate = views: path: let
    candidates = lib.filter (v: storage.within v.target path) views;
    view =
      lib.foldl' (a: b:
        if a == null || builtins.stringLength b.target > builtins.stringLength a.target
        then b
        else a)
      null
      candidates;
  in
    if view == null
    then path
    else view.source + lib.removePrefix view.target path;
  # Both fstab and systemd mounts can alias the same database.
  hostViews = lib.concatMap (m: let
    source = m.what or (m.device or "");
    flags = lib.concatMap (lib.splitString ",") (lib.toList (m.options or []));
  in
    lib.optional (lib.hasPrefix "/" source && lib.any (o: lib.elem o ["bind" "rbind"]) flags) {
      target = canonical m.where;
      inherit source;
    }) (lib.concatLists (lib.attrValues storage.backing));
  serviceViews = service: let
    shared =
      lib.mapAttrsToList (name: m: {
        source = sharedSources.${name};
        target =
          if m.target == null
          then sharedSources.${name}
          else canonical m.target;
      })
      service.idr.sharedMounts;
    binds = lib.concatMap (entry: let
      parts = lib.splitString ":" (lib.removePrefix "-" entry);
    in
      lib.optional (lib.length parts >= 2 && lib.hasPrefix "/" (lib.elemAt parts 1)) {
        source = lib.head parts;
        target = canonical (lib.elemAt parts 1);
      }) (lib.toList (config.systemd.services.${service.systemd.unitName}.serviceConfig.BindPaths or []));
  in
    shared ++ binds;
  # Compare overrides with one another and with the corresponding default
  # directories. Different targets can still open the same metadata.db.
  views =
    map (s: {
      c = s.idr.containerd;
      mounts = serviceViews s;
      overrides = configuredRoots s.idr.containerd;
    })
    enabled;
  ids = lib.unique (lib.concatMap (v: lib.attrNames v.overrides) views
    ++ lib.filter snapshotter (map baseNameOf (
      lib.concatMap (v: lib.mapAttrsToList (_: p: p.root_path) v.overrides) views
      ++ lib.optionals (enabled != []) (map (m: m.target) (hostViews ++ lib.concatMap (v: v.mounts) views))
    )));
  snapshotRoots = lib.concatMap ({
    c,
    mounts,
    overrides,
  }:
    lib.concatMap (id: let
      path = overrides.${id}.root_path or "${c.paths.root}/${id}";
      source = translate mounts (canonical path);
    in
      lib.optional (!(lib.elem id (c.settings.disabled_plugins or [])))
      (translate hostViews (canonical source)))
    ids)
  views;
  socketPaths = s: let
    c = s.idr.containerd;
    nri = c.settings.plugins."io.containerd.nri.v1.nri";
    debug = c.settings.plugins."io.containerd.server.v1.debug".address or "";
    active = id: !(lib.elem id (c.settings.disabled_plugins or []));
  in
    [c.paths.socket c.paths.ttrpcSocket]
    ++ lib.optional (active "io.containerd.server.v1.debug" && lib.hasPrefix "/" debug) debug
    ++ lib.optional (c.cri.enable
      && !(nri.disable or false)
      && !(nri.disable_connections or false)
      && active "io.containerd.nri.v1.nri")
    c.paths.nriSocket;
  sockets = map canonical (lib.concatMap socketPaths enabled);
in {
  key = toString ./nixos-module.nix;
  options.system.services = services;
  config = lib.mkMerge [
    {
      boot.kernelModules = lib.optional (runtimes != []) "overlay";
      # A second listener unlinks the first one's socket before binding.
      assertions = [
        {
          assertion = lib.allUnique snapshotRoots;
          message = "containerd snapshotters need separate storage. Effective host roots: ${lib.concatStringsSep ", " snapshotRoots}.";
        }
        {
          assertion = lib.allUnique sockets;
          message = "containerd instances need distinct Unix sockets: ${lib.concatStringsSep ", " sockets}.";
        }
      ];
    }
    (lib.optionalAttrs (options.environment ? persistence) {
      environment.persistence = lib.mkIf (impermanent && roots != []) {
        ${config.idr.preset.impermanence.persistDir}.directories =
          map (directory: {
            inherit directory;
            user = "root";
            group = "root";
            mode = "0700";
          })
          roots;
      };
    })
  ];
}
