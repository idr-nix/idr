# A nix-daemon as a mesh workload of its own, beside the machine's: it runs as
# a user of its own, in a user namespace that nix-nswrapper makes, where it is
# root and its builds have the user's range of subordinate IDs, and it keeps
# its paths in a store of its own, a chroot store under its root.
# The machine's nixos-module.nix gives it its user, its IDs and directories.
#
# nix-nswrapper maps the service user to root and maps the subordinate IDs
# for builds. Host root and other unmapped clients have the same peer UID
# inside the namespace. The socket controls access before Nix checks trust.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.nix-daemon;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};

  # idr's systemd module names the unit; without it, the directory of the
  # configuration data has its name.
  unit = config.systemd.unitName or (baseNameOf (dirOf config.configData."nix.conf".path));
  # User and group names of at most 31 characters, as useradd takes them,
  # also with `-clients`. Another name is shortened, keeps a hash of the
  # whole, and writes what a user name may not hold as `_`.
  short = let
    shortened = lib.concatMapStrings (character:
      if builtins.match "[a-z0-9_-]" character != null
      then character
      else "_") (lib.stringToCharacters (lib.toLower (builtins.substring 0 9 unit)));
  in
    if builtins.match "[a-z0-9_-]{1,18}" unit != null
    then unit
    else "${shortened}-${top.idr-lib.shortHash 8 unit}";
  user = "nixd-${short}";
  clients = "${user}-clients";
  inherit (cfg) root;
  socket = "/run/nix-daemons/${unit}/socket";
  home = "/var/cache/nix-daemons/${unit}";

  # What the machine gives: its Nix, its settings and its nix.conf, which this
  # daemon's includes, and the daemon's range of IDs. Stand-ins without the
  # machine's module, which an assertion asks for.
  machine =
    if cfg.machine != null
    then cfg.machine
    else {
      package = pkgs.nix;
      settings = {};
      nixConf = null;
      defaultSlot = 0;
      firstId = 0;
      idCount = 1;
    };
  package =
    if cfg.package != null
    then cfg.package
    else machine.package;

  # A setting of nix.conf. An `extra-` setting adds to a list: its
  # definitions add up, whether each is a string or a list. Of another
  # setting, lists add up and other values conflict, as they would in an
  # option of their own.
  plain = types.oneOf [types.bool types.int types.str (types.listOf (types.either types.str types.int))];
  setting =
    plain
    // {
      merge = loc: defs:
        if lib.hasPrefix "extra-" (lib.last loc)
        then (types.listOf (types.either types.str types.int)).merge loc (map (def: def // {value = lib.toList def.value;}) defs)
        else plain.merge loc defs;
    };
  # A setting's words, as nix.conf separates them.
  words = value:
    if lib.isList value
    then lib.concatMap words value
    else lib.filter (word: word != "") (lib.splitString " " (toString value));
  # A list setting as this daemon has it: its own value, or else the
  # machine's with what the machine adds, and what this daemon adds.
  effective = key:
    (
      if cfg.settings ? ${key}
      then words cfg.settings.${key}
      else words (machine.settings.${key} or []) ++ words (machine.settings."extra-${key}" or [])
    )
    ++ words (cfg.settings."extra-${key}" or []);
  # The caches that the daemon substitutes from, and those that its clients
  # may choose.
  caches = lib.unique (effective "substituters" ++ effective "trusted-substituters");
  gateway = config.idr.envoy.gateways.${cfg.egress};
  inMesh = top.idr-lib.mesh.inMesh (removeAttrs config.idr.mesh.peers [gateway.id]);
  endpoints = lib.unique (map top.idr-lib.httpHostPort caches);
  egressHosts = lib.filter (host: inMesh host == false) endpoints;
  # Names that the daemon reaches without the forward proxy: its caches,
  # through the static egress or in the mesh, mesh names, and the names of
  # its peers.
  noProxy = lib.concatStringsSep "," (lib.unique (
    map (host: lib.head (lib.splitString ":" host)) (lib.remove null endpoints)
    ++ [".mesh"]
    ++ map (name: lib.removePrefix "*" name) (lib.concatMap (peer: peer.names) (lib.attrValues config.idr.mesh.peers))
  ));
  proxyUrl = gateway.egress.forwardProxies.${cfg.forwardProxy}.url;

  netrcSecret = config.idr.secrets.netrc;
  # The settings that make the daemon work unprivileged, and its trust, which
  # its settings may not change.
  managed =
    {
      allowed-users = ["*"];
      trusted-users = lib.optional cfg.trusted "*";
      build-users-group = "";
      auto-allocate-uids = true;
      sandbox = true;
      start-id = machine.firstId;
      id-count = machine.idCount;
    }
    // lib.optionalAttrs (cfg.netrcFile != null) {netrc-file = netrcSecret.path;};
  owned = lib.attrNames managed ++ ["extra-allowed-users" "extra-trusted-users" "netrc-file"];
  refused = lib.filter (key: lib.elem key owned) (lib.attrNames cfg.settings);
  value = v:
    if lib.isList v
    then lib.concatMapStringsSep " " value v
    else if lib.isBool v
    then lib.boolToString v
    else toString v;
  lines = settings: let
    keys = lib.partition (lib.hasPrefix "extra-") (lib.attrNames settings);
  in
    lib.concatMapStrings (key: "${key} = ${value settings.${key}}\n") (keys.wrong ++ keys.right);
  # Settings of the machine's nix.conf that are root's: programs that the
  # machine's daemon runs for its builds, such as a niks3-upload hook, and
  # files that only root reads, as signing keys and the build machines'
  # credentials. The daemon's user would run them or fail to read them, so
  # the daemon has none unless its own settings give them. Nor can that user
  # write the machine's build-dir or, for use-cgroups, its unit's cgroup.
  rootSettings = {
    builders = "";
    post-build-hook = "";
    pre-build-hook = "";
    diff-hook = "";
    secret-key-files = [];
    use-cgroups = false;
    build-dir = "";
  };
  # The machine's nix.conf, then this daemon's settings over it, and last
  # what it needs.
  nixConf = ''
    include /etc/nix/nix.conf
    ${lines rootSettings}${lines cfg.settings}${lines managed}extra-experimental-features = local-overlay-store auto-allocate-uids
  '';
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [top.self.modules.service.preset top.self.modules.service.envoy-gateways];

  options.idr.nix-daemon = {
    settings = mkOption {
      type = types.attrsOf setting;
      default = {};
      example = {
        max-jobs = 8;
        system-features = ["kvm" "big-parallel"];
        min-free = 20 * 1024 * 1024 * 1024;
        max-free = 100 * 1024 * 1024 * 1024;
      };
      description = ''
        Settings for the service's `nix.conf`. They override the machine's
        settings, except those IDR manages. Definitions of an `extra-`
        setting concatenate, and so do lists of another setting; its other
        values conflict. IDR clears inherited `builders`,
        `post-build-hook`, `pre-build-hook`, `diff-hook`, `secret-key-files`
        and `build-dir`, and turns `use-cgroups` off, before it applies these
        settings.
      '';
    };
    trusted = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Whether the service's nix-daemon trusts every socket client or none.
        Host root and other unmapped clients appear as one user to Nix.
        A nix-grpc-store workload enables this option for a builder or
        when it grants trusted access.
      '';
    };
    netrcFile = mkOption {
      type = types.nullOr top.idr-lib.types.secret;
      default = null;
      description = "A runtime netrc secret for downloads by the service's nix-daemon, for example from private caches.";
    };
    egress = mkOption {
      type = types.nullOr types.nonEmptyStr;
      default = null;
      example = "outbound";
      description = ''
        Name under `idr.envoy.gateways` of the gateway for static cache routes.
        IDR adds HTTP and HTTPS destinations with hostnames to `egress.hosts`
        unless they lead to another mesh peer. For each of `substituters` and
        `trusted-substituters`, IDR uses the service's setting if present.
        Otherwise it uses the machine's `nix.settings` list and its `extra-`
        entries. IDR always includes the service's `extra-` entries.
      '';
    };
    forwardProxy = mkOption {
      type = types.nullOr types.nonEmptyStr;
      default = null;
      example = "downloads";
      description = ''
        Name of an `egress.forwardProxies` grant on the `egress` gateway.
        IDR sets `http_proxy`, `https_proxy` and their uppercase forms for
        the service's nix-daemon. Fixed-output builds can request these
        variables. The proxy exclusions include cache hostnames and mesh
        names. IDR defaults the grant's `tls` to `false` because fixed-output
        builds use their own CA bundles and Nix verifies their output hashes.
      '';
    };
    package = mkOption {
      type = types.nullOr types.package;
      default = null;
      defaultText = lib.literalMD "the machine's `nix.package`";
      description = "Nix 2.34 or newer, with `nix-nswrapper`.";
    };
    machine = mkOption {
      type = types.nullOr types.raw;
      default = null;
      internal = true;
      description = "What the machine's module gives the daemon: its Nix, settings and nix.conf, and the daemon's IDs.";
    };

    idSlot = mkOption {
      type = types.ints.unsigned;
      default = machine.defaultSlot;
      defaultText = lib.literalMD "a slot derived from the service's unit name";
      description = ''
        Zero-based index of the daemon's subordinate UID and GID range
        after the host's Nix build IDs. The machine's
        `idr.nix-daemon.buildSlots` sets the size of each range.
      '';
    };
    user = mkOption {
      type = types.str;
      readOnly = true;
      default = user;
      defaultText = lib.literalMD "`nixd-` and the service's name, a long one shortened and with a hash";
      description = "The daemon's user, which owns its store, and its own group of the same name.";
    };
    group = mkOption {
      type = types.str;
      readOnly = true;
      default = clients;
      defaultText = lib.literalMD "the daemon's user and `-clients`";
      description = "The group of the daemon's clients, which may connect to its socket. Root always may.";
    };
    root = mkOption {
      type = types.str;
      example = "/srv/builds";
      description = ''
        The root of the service's store. Store files reside under
        `<root>/nix/store`. The database and logs reside under `<root>/nix/var`.
        The machine creates missing directories and gives ownership to the
        service's nix-daemon user, even if `root` is an existing mount point.
      '';
    };
    socket = mkOption {
      type = types.str;
      readOnly = true;
      default = socket;
      defaultText = lib.literalMD "`/run/nix-daemons/<name>/socket`";
      description = "The daemon's socket.";
    };
    store = mkOption {
      type = types.str;
      readOnly = true;
      default = "unix://${socket}?root=${root}";
      defaultText = lib.literalMD "`unix://<socket>?root=<root>`";
      description = "The store URI of the daemon's clients, as `NIX_REMOTE` or `--store`: they read its paths under `root`.";
    };
    nixConfDir = mkOption {
      type = types.str;
      readOnly = true;
      default = dirOf config.configData."nix.conf".path;
      defaultText = lib.literalMD "the directory of the service's `nix.conf`";
      description = "The directory of the daemon's `nix.conf`, as `NIX_CONF_DIR`, for a client that offers what the daemon builds.";
    };
    socketUnit = mkOption {
      type = types.str;
      readOnly = true;
      default = "${unit}.socket";
      defaultText = lib.literalMD "`<name>.socket`";
      description = "The unit of the daemon's socket.";
    };
  };

  config = lib.mkMerge [
    {
      assertions = let
        check = assertion: message: {
          inherit assertion;
          message = "idr.nix-daemon of service ${unit}: ${message}";
        };
      in [
        (check (cfg.machine != null) "the machine needs top.inputs.idr.modules.nixos.nix-daemon among its imports, which gives the daemon its user and store.")
        (check (lib.versionAtLeast package.version "2.34") "its Nix is ${package.version}; nix-nswrapper needs 2.34 or newer.")
        (check (refused == []) "settings sets ${lib.concatStringsSep ", " refused}, which IDR sets: use trusted and netrcFile.")
        (check (cfg.forwardProxy == null || cfg.egress != null) "forwardProxy names a grant of the egress gateway, which needs egress.")
        # tmpfiles.d and a store URI take the path as it is.
        (check (builtins.match "(/[A-Za-z0-9_+@-][A-Za-z0-9._+@-]*)+" cfg.root != null) "root is ${cfg.root}, not an absolute path whose components are of letters, digits and ._+@-, none starting with ., without a trailing /.")
        (check (!(lib.hasPrefix "${builtins.storeDir}/" "${cfg.root}/")) "root is in the Nix store.")
        (check (!(lib.hasPrefix "/nix/var/nix/" "${cfg.root}/")) "root is inside /nix/var/nix, the machine's nix-daemon's state.")
      ];

      idr.network = {
        # The build sandbox makes namespaces, and newuidmap and newgidmap
        # are wrappers with file capabilities, which NoNewPrivileges would
        # disarm. The daemon's user cannot leave the workload's network
        # namespace, which root owns.
        confine = false;
      };

      idr.secrets = lib.mkIf (cfg.netrcFile != null) {
        # nix-nswrapper drops the supplementary groups: the daemon reads the
        # file by its own group.
        netrc = {
          secrets.NETRC = cfg.netrcFile;
          template = "$NETRC";
          group = user;
        };
      };
      idr.secrets-used = lib.optional (cfg.netrcFile != null) cfg.netrcFile;

      configData."nix.conf".text = nixConf;

      idr.drain.triggers = [(toString machine.firstId) (toString machine.idCount)];

      process.argv = [
        "${package}/libexec/nix-nswrapper"
        (toString machine.firstId)
        (toString machine.idCount)
        "${package}/bin/nix-daemon"
        "--daemon"
      ];

      systemd.socket = {
        description = "Nix daemon ${unit} socket";
        wantedBy = ["sockets.target"];
        listenStreams = [socket];
        socketConfig = {
          SocketMode = "0660";
          SocketGroup = clients;
          # nix-daemon takes only a socket of this name from systemd.
          FileDescriptorName = "nix-daemon.socket";
        };
      };

      # The build sandbox needs user namespaces and privileged ID mapping wrappers.
      idr.preset.enable = lib.mkOverride 900 false;
      systemd.service = {
        description = "Nix daemon ${unit}";
        requires = ["${unit}.socket"];
        after = ["${unit}.socket"];
        # newuidmap and newgidmap, which nix-nswrapper runs, are wrappers
        # with file capabilities.
        path = [package "/run/wrappers"];
        environment =
          {
            NIX_REMOTE = "local?root=${root}";
            NIX_STATE_DIR = "${root}/nix/var/nix";
            NIX_LOG_DIR = "${root}/nix/var/log/nix";
            NIX_CONF_DIR = cfg.nixConfDir;
            HOME = home;
          }
          # Nix passes these to fixed-output builds that list them in
          # impureEnvVars.
          // lib.optionalAttrs (cfg.forwardProxy != null) (lib.genAttrs ["http_proxy" "https_proxy" "HTTP_PROXY" "HTTPS_PROXY"] (_: proxyUrl)
            // lib.genAttrs ["no_proxy" "NO_PROXY"] (_: noProxy));
        restartTriggers = [config.configData."nix.conf".source] ++ lib.optional (machine.nixConf != null) machine.nixConf;
        # As the machine's own: the socket stays while it restarts, and the
        # builds of its connections go on.
        stopIfChanged = false;
        unitConfig.RequiresMountsFor = [root];
        serviceConfig = {
          User = user;
          Group = user;
          KillMode = "process";
          ProtectSystem = "strict";
          ReadWritePaths = [root];
          CacheDirectory = "nix-daemons/${unit}";
          PrivateTmp = true;
          LimitNOFILE = 1048576;
        };
      };
    }
    (lib.mkIf (cfg.egress != null) {
      idr.envoy.gateways.${cfg.egress} = {
        egress.hosts = egressHosts;
        egress.forwardProxies = lib.mkIf (cfg.forwardProxy != null) {
          ${cfg.forwardProxy}.tls = lib.mkDefault false;
        };
      };
    })
  ];
}
