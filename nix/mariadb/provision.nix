# Applies the declared databases, logins and grants over the server's socket.
# It never drops a database or an account.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.mariadb;
  mesh = config.idr.mesh;
  unit = config.systemd.unitName;
  dir = "mariadb-${unit}-provision";
  runtime = "/run/${dir}";
  declaration = "mariadb-provision";
  galera = cfg.galera.enable or false;
  clients = lib.attrValues cfg.clients;

  # GRANT reads _ and % in a database name as wildcards.
  grantPattern = lib.replaceStrings ["\\" "_" "%"] ["\\\\" "\\_" "\\%"];
  # The server reports ALL PRIVILEGES as the single privileges.
  expand = privileges:
    lib.sort lib.lessThan (lib.unique (
      if lib.elem "ALL PRIVILEGES" privileges
      then
        lib.subtractLists ["ALL PRIVILEGES" "GRANT OPTION"] (import ./provision/privileges.nix)
        ++ lib.filter (p: p == "GRANT OPTION") privileges
      else privileges
    ));

  plan = top.idr-lib.secretSettings {
    inherit pkgs;
    name = "${unit}-provision";
    settings = {
      databases =
        lib.mapAttrsToList (name: database: {
          inherit name;
          inherit (database) characterSet collation;
        })
        cfg.databases;
      accounts = lib.concatLists (lib.mapAttrsToList (client: c:
        lib.mapAttrsToList (login: l: {
          inherit client login;
          inherit (c) adopt;
          inherit (l) password expires;
          # The mesh's inbound rule limits where mesh clients connect from.
          host =
            if c.meshId == null
            then "127.0.0.1"
            else "%";
          grants = lib.mapAttrsToList (database: grant: {
            pattern = grantPattern database;
            privileges = expand grant.privileges;
          }) (lib.filterAttrs (_: grant: grant.privileges != []) c.databases);
        })
        c.logins)
      cfg.clients);
    };
  };
  # The expiry of a previousOf file must not publish a newer declaration.
  previousPaths = map (l: l.password.path) (lib.filter (l: l.expires != null) (lib.concatMap (c: lib.attrValues c.logins) clients));

  # What differs between machines stays out of the shared declaration.
  profile = pkgs.writeText "${unit}-provision-profile.json" (builtins.toJSON {
    inherit galera;
    inherit (cfg) socket;
    client = [
      (lib.getExe' cfg.package "mariadb")
      "--no-defaults"
      "--socket=${cfg.socket}"
      "--user=${cfg.user}"
      "--skip-ssl"
      "--connect-timeout=10"
      "--default-character-set=utf8mb4"
      "--batch"
      "--raw"
      "--skip-column-names"
    ];
    sha1sum = lib.getExe' pkgs.coreutils "sha1sum";
    # A member that is not ready answers only dirty reads.
    observe =
      lib.optionalString galera "SET SESSION wsrep_dirty_reads = ON, wsrep_sync_wait = 0;\n"
      + builtins.readFile ./provision/observe.sql;
    session =
      "SET SESSION sql_mode = 'STRICT_ALL_TABLES,NO_AUTO_CREATE_USER', lock_wait_timeout = 15"
      + lib.optionalString galera ", wsrep_OSU_method = 'TOI'";
    monitor =
      if config.idr.telemetry.collecting or false
      then cfg.telemetry.user or null
      else null;
    check =
      if mesh.enable
      then mesh.declarations.${declaration}.check
      else null;
    metrics = cfg.provision.metricsFile;
  });
  program = pkgs.writers.writeNu "mariadb-provision" (builtins.readFile ./provision/provision.nu);
in {
  _class = "service";
  key = toString ./provision.nix;

  options.idr.mariadb = {
    databases = mkOption {
      default = {};
      example = {orders.characterSet = "utf8mb4";};
      description = "Databases to create when missing. Those of the clients are added. None is ever deleted.";
      type = types.attrsOf (types.submodule {
        options = {
          characterSet = mkOption {
            type = types.nullOr (types.strMatching "[A-Za-z0-9_]+");
            default = null;
            description = "Default character set, applied when the database is created. Null takes the server's.";
          };
          collation = mkOption {
            type = types.nullOr (types.strMatching "[A-Za-z0-9_]+");
            default = null;
            description = "Default collation, applied when the database is created. Null takes that of the character set.";
          };
        };
      });
    };
    provision.metricsFile = mkOption {
      type = types.str;
      internal = true;
      readOnly = true;
      default = "${runtime}/metrics.prom";
      description = "Prometheus metrics of the provisioner.";
    };
  };

  config = {
    assertions = [
      {
        assertion = lib.all (name: builtins.match "[^[:cntrl:]]*[^[:cntrl:] ]" name != null) (lib.attrNames cfg.databases);
        message = "The database names of MariaDB ${unit} must not be empty, contain control characters or end in a space.";
      }
    ];
    idr.mariadb.databases = lib.mkMerge (map (c: lib.mapAttrs (_: _: {}) c.databases) clients);
    idr.secrets-used = plan.secrets;
    idr.secrets-restarts-units.provision = plan.restartTargets;
    idr.network.units = lib.optional (!mesh.enable) "provision";
    idr.mesh = lib.mkIf mesh.enable {
      units = ["provision"];
      declarations.${declaration} = {
        file = plan.placeholders;
        lease = declaration;
        secrets = lib.filter (s: !lib.elem s.path previousPaths) plan.secrets;
      };
    };
    systemd.services.provision = {
      description = "Provision MariaDB ${unit}";
      wantedBy = lib.optional (!mesh.enable) "${unit}.service";
      after = lib.optional (!mesh.enable) "${unit}.service";
      partOf = lib.optional (!mesh.enable) "${unit}.service";
      environment.HOME = runtime;
      serviceConfig = {
        # The server admits this user as administrator through its socket.
        DynamicUser = true;
        User = cfg.user;
        RuntimeDirectory = dir;
        RuntimeDirectoryMode = "0700";
        UMask = "0077";
        LoadCredential = plan.credentials;
        ExecStartPre = plan.render "${runtime}/plan.json";
        ExecStart = "${program} ${profile} ${runtime}/plan.json";
        Restart = "always";
        RestartSec = 10;
      };
    };
  };
}
