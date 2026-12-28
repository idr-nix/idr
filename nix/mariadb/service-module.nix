top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkOption types;
  inherit (top.idr-lib) isSecret;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.mariadb;
  inherit (config.idr) mesh;
  unit = config.systemd.unitName;
  instance = "mariadb-${unit}";
  runtime = "/run/${instance}";
  server = lib.getExe' cfg.package "mariadbd";

  # MariaDB treats dashes and underscores in option names alike.
  normalize = key: lib.removePrefix "loose_" (lib.replaceStrings ["-"] ["_"] (lib.toLower key));
  entriesOf = groups:
    lib.concatMap (lib.mapAttrsToList (key: value: {
      name = normalize key;
      inherit key value;
    })) (map (lib.filterAttrs (_: value: value != null)) (lib.attrValues groups));
  entries = entriesOf cfg.settings;
  secretsOf = names: lib.filter isSecret (map (entry: entry.value) (lib.filter (entry: lib.elem entry.name names) entries));

  # These options take a path. The server reads the TLS files again on
  # FLUSH SSL, so they stay at the path where the machine renews them.
  tlsFiles = ["ssl_ca" "ssl_cert" "ssl_key" "ssl_crl" "tca" "tcert" "tkey"];
  startupFiles = ["file_key_management_filename" "init_file"];
  tlsSecrets = secretsOf tlsFiles;
  startupSecrets = secretsOf startupFiles;
  fileSecrets = lib.unique (tlsSecrets ++ startupSecrets);

  owned = {
    inherit (cfg) port socket;
    basedir = "${cfg.package}";
    datadir = cfg.dataDir;
    pid_file = "${runtime}/mariadbd.pid";
  };
  serverGroups = lib.filterAttrs (group: _: builtins.match "(mysqld|mariadbd|server|mariadb)(-[0-9.]+)?|galera" group != null) cfg.settings;
  conflicts = lib.unique (map (entry: entry.key) (lib.filter (entry: owned ? ${entry.name} || entry.name == "user") (entriesOf serverGroups)));
  settings = let
    paths = lib.mapAttrs (_:
      lib.mapAttrs (key: value:
        if isSecret value && lib.elem (normalize key) (tlsFiles ++ startupFiles)
        then toString value.path
        else value))
    cfg.settings;
  in
    paths // {mysqld = (paths.mysqld or {}) // owned;};
  rendered = top.idr-lib.secretSettings {
    inherit pkgs settings;
    name = "mariadb";
  };

  exposed = lib.filter (entry:
    !isSecret entry.value
    && (lib.elem entry.name ["password" "wsrep_sst_auth" "hashicorp_key_management_token"]
      || (entry.name == "file_key_management_filekey" && !lib.hasPrefix "FILE:" (toString entry.value))))
  entries;

  start = pkgs.writers.writeNu "mariadb-start" (builtins.readFile ./start.nu);
  parameters = pkgs.writeTextFile {
    name = "mariadb-start.json";
    text = builtins.toJSON {
      inherit runtime server;
      inherit (cfg) user;
      data = cfg.dataDir;
      basedir = "${cfg.package}";
      install = lib.getExe' cfg.package "mariadb-install-db";
      hook = cfg.startup.command;
    };
    # With --help the server parses every option, then exits before it opens
    # any data.
    checkPhase = lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''
      ${start} render ${rendered.placeholders} check.cnf
      ${server} --defaults-file="$PWD/check.cnf" --verbose --help > /dev/null
    '';
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (lib.modules.importApply ./clients.nix top)
    (lib.modules.importApply ./provision.nix top)
    (lib.modules.importApply ./galera.nix top)
    (lib.modules.importApply ./telemetry.nix top)
    (top.idr-lib.blockSecretRotation "MariaDB ${unit} still needs the previous encryption keys to read its data. Add a key version to the key file instead of replacing it."
      (secretsOf ["file_key_management_filename" "file_key_management_filekey"]))
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${instance}";};})
  ];

  options.idr.mariadb = {
    package = lib.mkPackageOption pkgs "mariadb" {};
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 3306;
      description = "TCP port for MariaDB clients.";
    };
    settings = mkOption {
      type = let
        atom = types.oneOf [types.bool types.int types.float types.str top.idr-lib.types.settingsSecret];
      in
        types.attrsOf (types.attrsOf (types.nullOr (types.either atom (types.listOf atom))));
      default = {};
      example = lib.literalExpression ''
        {
          mysqld = {
            innodb_buffer_pool_size = "4G";
            max_connections = 500;
            plugin_load_add = ["auth_ed25519" "server_audit"];
            ssl_cert = "/etc/orders-db/server.crt";
            ssl_key = {sopsFile = ./orders-db.enc.json; key = "tls-key";};
          };
        }
      '';
      description = ''
        MariaDB option file as groups of options, such as `mysqld`. `true`
        writes an option without a value, `false` writes `OFF`, a list repeats
        the option and null omits it. Groups are written in alphabetical order,
        and the server uses the last value it reads. A secret supplies the
        path of its file for the TLS files, `init_file` and
        `file_key_management_filename`, or its contents otherwise. A changed
        TLS file is loaded without a restart. IDR sets the port, socket and
        directories.
      '';
    };
    user = mkOption {
      type = types.strMatching "[a-z_][a-z0-9_-]{0,30}";
      default = "mdb-${builtins.substring 0 12 (builtins.hashString "sha256" (
        if mesh.enable
        then mesh.id
        else unit
      ))}";
      defaultText = lib.literalMD "`mdb-` and a hash of the mesh ID, or of the unit name without a mesh.";
      description = ''
        Dynamic system user of the server. The database administrator of the
        same name logs in from this user over the local socket. The name is
        stored in the database: keep the previous one when you add a mesh ID
        to an existing database or change it.
      '';
    };
    dataDir = mkOption {
      type = types.str;
      readOnly = true;
      internal = true;
      default = "/var/lib/${instance}";
      defaultText = lib.literalExpression ''"/var/lib/mariadb-''${unit}"'';
      description = "Data directory of the server.";
    };
    socket = mkOption {
      type = types.str;
      readOnly = true;
      internal = true;
      default = "${runtime}/mysqld.sock";
      defaultText = lib.literalExpression ''"/run/mariadb-''${unit}/mysqld.sock"'';
      description = "Unix socket of the server.";
    };
    startup.command = mkOption {
      type = types.nullOr (types.nonEmptyListOf types.str);
      default = null;
      internal = true;
      description = ''
        Command that decides how the server starts, run as its user after
        my.cnf is written beside the socket. It prints
        `{"version": 1, "action": "start" | "initialize" | "join", "args": [...]}`
        with further arguments for mariadbd. A failure aborts the start.
        `initialize` also resumes an interrupted initialization, which
        `.idr-ready` in the data directory marks.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "MariaDB service ${unit} needs a private network namespace. Set idr.mesh.id or use idr.network.join outside the mesh.";
      }
      {
        assertion = (config.idr.dataDirs.default.path or null) != null;
        message = "Set idr.dataDirs.default.path of MariaDB service ${unit} to a persistent directory. The default machine resets its root filesystem at boot.";
      }
      {
        assertion = lib.stringLength cfg.socket <= 107;
        message = "The name of MariaDB service ${unit} is too long for its Unix socket path ${cfg.socket}.";
      }
      {
        assertion = conflicts == [];
        message = "MariaDB service ${unit} manages these settings itself: ${lib.concatStringsSep ", " conflicts}. Set idr.mariadb.port, idr.mariadb.user and idr.dataDirs.default.path instead.";
      }
      {
        assertion =
          lib.all (group: builtins.match "[A-Za-z0-9_.-]+" group != null) (lib.attrNames cfg.settings)
          && lib.all (entry: builtins.match "[A-Za-z0-9_.-]+" entry.key != null) entries;
        message = "Use MariaDB group and option names in idr.mariadb.settings of ${unit}.";
      }
      {
        assertion = exposed == [];
        message = "Use secret references for these settings of MariaDB service ${unit}: ${lib.concatMapStringsSep ", " (entry: entry.key) exposed}.";
      }
    ];

    # A reverse DNS lookup for each connection would tie logins to the resolver.
    idr.mariadb.settings.mysqld.skip-name-resolve = mkDefault true;

    idr.secrets-used = lib.unique (rendered.secrets ++ fileSecrets);
    idr.secrets-restarts = lib.unique (rendered.restartTargets ++ map (secret: secret.restartTarget) startupSecrets);
    idr.secrets-reloads = lib.unique (map (secret: secret.reloadTarget) (lib.subtractLists (rendered.secrets ++ startupSecrets) tlsSecrets));

    process.argv = [(toString start) (toString parameters)];

    systemd.service = {
      description = "MariaDB ${unit}";
      # mariadb-install-db is a shell script.
      path = [pkgs.gawk pkgs.hostname-debian];
      serviceConfig = {
        Type = "notify";
        DynamicUser = true;
        User = cfg.user;
        # In a user namespace of its own, the server would see the users of
        # other units as nobody and refuse their unix_socket logins.
        PrivateUsers = false;
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        WorkingDirectory = cfg.dataDir;
        RuntimeDirectory = [instance];
        # Local clients of other users reach the socket. The umask protects
        # the option file beside it.
        RuntimeDirectoryMode = "0755";
        UMask = "0077";
        LoadCredential = rendered.credentials;
        SupplementaryGroups = lib.unique (map (secret: secret.group) fileSecrets);
        AmbientCapabilities = lib.optional (cfg.port < 1024) "CAP_NET_BIND_SERVICE";
        MemoryDenyWriteExecute = false; # PCRE2 compiles patterns at runtime.
        LimitNOFILE = mkDefault 1048576;
        ExecStartPre = [(rendered.render "${runtime}/settings.json")];
        ExecReload = lib.mkIf (tlsSecrets != []) [
          ''${lib.getExe' cfg.package "mariadb"} --no-defaults --socket=${cfg.socket} --user=${cfg.user} "--execute=FLUSH LOCAL SSL"''
        ];
        RestartSec = 5;
        # Crash recovery and a state transfer take as long as the data needs.
        TimeoutStartSec = mkDefault "infinity";
        TimeoutStopSec = mkDefault "15min";
      };
    };
  };
}
