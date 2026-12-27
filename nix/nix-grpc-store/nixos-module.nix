# What a machine does for its nix-grpc-daemon workloads: it admits them to the
# nix-daemon behind each, trusts them there where they build, and points that
# daemon at their farm's cache. That is the machine's own nix-daemon, whose
# users the workloads' are, or a service of `modules.service.nix-daemon`,
# whose clients' group they join. A nix-daemon at a socket of the operator's
# is left as it is.
top: {
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  machine = config;

  # The workloads of the machine, nested services too, by unit.
  workloads = top.idr-lib.concatMapServices (unit: service:
    lib.optional ((service.idr or {}) ? nix-grpc-store) {
      inherit unit;
      settings = service.idr.nix-grpc-store;
    })
  config.system.services;
  # The workloads of a nix-daemon that idr configures, by the name of its
  # service, null for the machine's own. One at a socket of the operator's
  # is left as it is.
  behind = daemon: lib.filter (workload: workload.settings.backend.managed && workload.settings.backend.daemon == daemon) workloads;
  daemons = [null] ++ lib.unique (lib.filter (daemon: daemon != null) (map (workload: workload.settings.backend.daemon) workloads));
  # Builders by the socket of their nix-daemon, whose capacity they share.
  sharing = lib.groupBy (workload: workload.settings.proxySocket) (lib.filter (workload: lib.elem "builder" workload.settings.roles) workloads);
  # A file, or what a secret is made from, to compare: a source written in
  # place has a name for each workload that gives it. Paths are not copied
  # into the store, as toJSON would, and the machines that a source names as
  # recipients are not evaluated.
  sameness = value: let
    plain = v:
      if lib.isPath v
      then toString v
      else if lib.isAttrs v && !(v ? outPath)
      then lib.mapAttrs (_: plain) (removeAttrs v ["recipientMachines"])
      else if lib.isList v
      then map plain v
      else v;
  in
    builtins.toJSON (plain (
      if top.idr-lib.isSecret value && value ? source
      then top.idr-lib.secretSourceOf value
      else value
    ));

  # What the workloads behind a nix-daemon need of it: the farm's cache,
  # with its keys and read credentials.
  cacheSettings = served: let
    caches = lib.filter (settings: settings.niks3 != null) (map (workload: workload.settings) served);
  in
    lib.optionalAttrs (caches != []) {
      extra-substituters = lib.unique (lib.filter (url: url != null) (map (settings: settings.niks3.cacheUrl) caches));
      extra-trusted-public-keys = lib.unique (lib.concatMap (settings: settings.niks3.publicKeys) caches);
      # A path that another node has just published must be found at once.
      narinfo-cache-negative-ttl = 0;
    };
  netrcOf = served: lib.findFirst (netrc: netrc != null) null (map (workload: workload.settings.backend.netrc) served);

  # The machine's own daemon: the workloads' users join those that its
  # configuration lists, which admits every user by default.
  machineSettings = let
    served = behind null;
    netrc = netrcOf served;
  in
    lib.optionalAttrs (served != []) {
      extra-allowed-users = map (workload: workload.settings.user) served;
      extra-trusted-users = map (workload: workload.settings.user) (lib.filter (workload: workload.settings.backend.trusted) served);
    }
    // cacheSettings served
    // lib.optionalAttrs (netrc != null) {netrc-file = toString netrc.path;};

  # The machine's entries in /etc with their paths, to find a nix.conf. Paths
  # end in a slash: a directory's begins those of what is in it, and no others.
  plainPath = path: "/" + lib.concatMapStrings (part: "${part}/") (lib.filter (part: part != "") (lib.splitString "/" path));
  etcFiles = map (file: file // {path = plainPath "/etc/${file.target}";}) (lib.filter (file: file.enable) (lib.attrValues machine.environment.etc));

  # A workload learns the nix-daemon service that it names; a nix-daemon
  # service learns what the workloads behind it need.
  serviceModule = prefix: {
    name,
    config,
    options,
    ...
  }: let
    unit = top.idr-lib.serviceUnitName prefix name;
    named = config.idr.nix-grpc-store.backend.daemon;
    inherit (config.idr.nix-grpc-store.backend) nixConfDir nixDaemon;
    target = machine.system.services.${named};
    served = behind unit;
    netrc = netrcOf served;
  in {
    options.services = mkOption {
      type = types.attrsOf (types.submoduleWith {
        class = "service";
        modules = [(serviceModule unit)];
      });
    };
    config = lib.mkMerge [
      (lib.optionalAttrs (options ? idr.nix-grpc-store.backend.nixDaemon) {
        idr.nix-grpc-store.backend = {
          nixDaemon =
            if named != null && machine.system.services ? ${named} && (target.idr or {}) ? nix-daemon
            then target.idr.nix-daemon
            else null;
          nixConfFiles = let
            # The entry is the file or a directory above it.
            fileIn = directory: let
              path = plainPath "${directory}/nix.conf";
            in
              lib.filter (file: lib.hasPrefix file.path path) etcFiles;
            own = lib.optionals (nixConfDir != null) (fileIn nixConfDir);
            generated = fileIn "/etc/nix" ++ lib.optionals (nixDaemon != null) (fileIn nixDaemon.nixConfDir);
            # A nix-daemon service's nix.conf includes the machine's, and one
            # of the operator's may include either, unless its text shows that
            # it does not. An entry keeps its text when its source is another.
            includes = line: builtins.match "[[:space:]]*!?include[[:space:]].*" line != null;
            mayInclude = file: file.text == null || file.source.text or null != file.text || lib.any includes (lib.splitString "\n" file.text);
          in
            lib.unique (map (file: file.source) (lib.optionals (lib.all mayInclude own) generated ++ own));
        };
      })
      (lib.optionalAttrs (options ? idr.nix-daemon.settings && prefix == "") {
        idr.nix-daemon = lib.mkIf (served != []) {
          settings = cacheSettings served;
          trusted = lib.mkIf (lib.any (workload: workload.settings.backend.trusted) served) true;
          netrcFile = lib.mkIf (netrc != null) netrc;
        };
      })
    ];
  };
  nixPackage = config.nix.package;
in {
  key = toString ./nixos-module.nix;
  imports = [(lib.modules.importApply ./client.nix top) top.self.modules.nixos.nix-daemon];

  options.system.services = mkOption {
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [(serviceModule "")];
    });
  };

  config = lib.mkMerge [
    {
      assertions =
        lib.mapAttrsToList (socket: shared: {
          assertion = lib.length shared < 2 || lib.all (workload: workload.settings.maxJobs != null) shared;
          message = "Builders ${lib.concatMapStringsSep ", " (workload: workload.unit) shared} share the nix-daemon at ${socket}, and with it its capacity: give each a maxJobs, of which the sum is what the daemon builds at once.";
        })
        sharing
        ++ map (daemon: let
          # What each file is made from: the machine makes one for each
          # workload with cacheCredentials, at a path of its own.
          netrcs = lib.unique (lib.concatMap (workload: let
            cache = workload.settings.niks3;
          in
            lib.optional (workload.settings.netrc != null) (
              if cache.cacheCredentials != null
              then [cache.cacheUrl cache.cacheCredentials.user (sameness cache.cacheCredentials.password)]
              else sameness cache.netrcFile
            )) (behind daemon));
        in {
          assertion = lib.length netrcs < 2;
          message = "The workloads behind the nix-daemon ${
            if daemon == null
            then "of the machine"
            else daemon
          } give different niks3.netrcFile files or cacheCredentials, of which the daemon reads one.";
        })
        daemons;
      nix.settings = machineSettings;
    }
    # What nix-grpc-store-ops knows of the workloads.
    (lib.mkIf (workloads != []) {
      environment.etc."nix-grpc-store/workloads.json".text = builtins.toJSON (lib.listToAttrs (map (workload: let
        s = workload.settings;
        isolated = s.backend.managed && s.backend.nixDaemon != null;
      in
        lib.nameValuePair workload.unit {
          inherit (s) roles;
          inherit (s.endpoints) health scrape;
          socket = s.proxySocket;
          inherit (s.backend) store;
          # The store's build logs, and the user that writes them.
          logs =
            if isolated
            then "${s.backend.nixDaemon.root}/nix/var/log/nix"
            else "/nix/var/log/nix";
          logOwner =
            if isolated
            then s.backend.nixDaemon.user
            else null;
        })
      workloads));
      environment.systemPackages = [
        (pkgs.writers.writeNuBin "nix-grpc-store-ops" {
            makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.curl pkgs.util-linux pkgs.gnutar nixPackage config.systemd.package])];
          }
          (builtins.readFile ./ops.nu))
      ];
    })
  ];
}
