top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkOption types;
  inherit (top.idr-lib) isSecret;
  system = systemdPackage.stdenv.hostPlatform.system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  cfg = config.idr.sonarqube;
  inherit (cfg) package settings;
  unit = config.systemd.unitName;
  instance = "sonarqube-${unit}";
  runtime = "/run/${instance}";
  index = "/var/lib/${instance}/index";
  context = settings."sonar.web.context" or "";
  url = "http://[::1]:${toString cfg.port}${context}";
  database = settings."sonar.jdbc.url" or "";
  oracle = lib.isString database && lib.hasPrefix "jdbc:oracle:" database;
  extension = path: jar: "${pkgs.coreutils}/bin/ln -sfn -- ${jar} extensions/${path}.jar";
  owned = {
    "sonar.path.data" = index;
    "sonar.path.logs" = "/var/lib/${instance}/logs";
    "sonar.path.temp" = "/tmp/sonarqube";
    "sonar.web.host" = "::1";
    "sonar.web.port" = cfg.port;
  };
  conflicts = lib.attrNames (builtins.intersectAttrs settings owned);
  credentials = lib.filterAttrs (_: isSecret) settings;
  admin = cfg.adminPassword;
  generator = admin.generation.generate or {};
  rotating = generator ? script && admin.generation.rotate != null;
  next =
    if rotating
    then
      top.idr-lib.secretFrom "${admin.source.identity}-next" {
        nextOf = admin;
        inherit (admin.source) format;
      }
    else null;
  passwords =
    [admin]
    ++ lib.optionals rotating [
      next
      (top.idr-lib.secretFrom "${admin.source.identity}-previous" {
        previousOf = admin;
        retainFor = 172800;
      })
    ];
  sensitive = field: builtins.match ".*(password|passcode|secret|token)" (lib.toLower field) != null;
  property = value:
    if lib.isBool value
    then lib.boolToString value
    else toString value;
  template =
    (pkgs.formats.javaProperties {}).generate "${instance}.properties"
    (lib.mapAttrs (_: property) (removeAttrs settings (lib.attrNames credentials) // owned));
  configure = pkgs.writers.writeNu "sonarqube-configure" (builtins.readFile ./configure.nu);
  bootstrap = pkgs.writers.writeNu "sonarqube-bootstrap" (builtins.readFile ./bootstrap.nu);
  api = config.systemd.lib.escapeSystemdExecArgs [bootstrap (lib.getExe pkgs.curl) url];
  reconcile =
    "${api} $MAINPID "
    + (
      if rotating
      then config.systemd.lib.escapeSystemdExecArgs (map (s: s.path) passwords)
      else "%d/admin"
    );
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (lib.modules.importApply ./ha.nix {inherit top instance index url;})
    (lib.modules.importApply ./auth.nix top)
    (lib.modules.importApply ./provision.nix {inherit top bootstrap url next;})
    (lib.modules.importApply ./telemetry.nix {inherit top url;})
    (top.idr-lib.blockSecretRotation "SonarQube ${unit} must re-encrypt settings before changing its encryption key." [settings."sonar.secretKeyPath" or null])
    (top.idr-lib.blockSecretRotation "SonarQube ${unit} uses one JDBC login. Switch to a second database login before retiring the old one." [settings."sonar.jdbc.password" or null])
    (top.idr-lib.blockSecretRotation "SonarQube ${unit} signs active sessions with one key. Coordinate signing key replacement across candidates." [settings."sonar.auth.jwtBase64Hs256Secret" or null])
    (top.idr-lib.blockSecretRotation "SonarQube ${unit} needs a local password generator for the administrator's prepared and previous passwords." (lib.optional (!rotating) admin))
  ];

  options.idr.sonarqube = {
    package = mkOption {
      type = types.package;
      default = top.self.packages.${system}.sonarqube;
      defaultText = lib.literalMD "The IDR SonarQube Community Build server package.";
      description = "SonarQube Community Build distribution, with its JDK in passthru.jdk.";
    };
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 9000;
      description = "HTTP port on the service's private IPv6 loopback.";
    };
    settings = mkOption {
      type = types.lazyAttrsOf (types.oneOf [types.bool types.int types.float types.str top.idr-lib.types.settingsSecret]);
      default = {};
      description = ''
        Native sonar.properties with quoted, dotted keys. Supply an external
        database URL and any credentials it requires. A secret supplies its
        value at startup, except sonar.secretKeyPath which receives a file.
        The module sets the web listener, data, log and temporary paths.
      '';
    };
    plugins = mkOption {
      type = types.listOf types.path;
      default = [];
      description = "Additional plugin JARs to install at every startup.";
    };
    oracleDriver = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "Oracle JDBC driver JAR, required only for an Oracle database.";
    };
    adminPassword = mkOption {
      type = top.idr-lib.types.secret;
      description = ''
        Password of the local admin account. The service replaces the
        initial factory password before accepting traffic. On an existing
        database supply the current password. A rotating script generator
        supplies the successor and predecessor for live password changes.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give SonarQube ${unit} a private namespace with idr.mesh.id or idr.network.join. Only trusted programs may share its loopback.";
      }
      {
        assertion = generator == {} || generator ? script;
        message = "SonarQube ${unit} needs an administrator password of at least 12 characters including uppercase, lowercase, a digit and punctuation. Use generate.script to guarantee all four character classes.";
      }
      {
        # JdbcSettings prefers embeddedDatabase.port even with an external URL.
        assertion = lib.isString database && builtins.match "jdbc:(postgresql|oracle|sqlserver):.+" database != null && !(settings ? "sonar.embeddedDatabase.port");
        message = "Set idr.sonarqube.settings.\"sonar.jdbc.url\" on ${unit} to a supported external database URL.";
      }
      {
        assertion = oracle == (cfg.oracleDriver != null);
        message = "Provide idr.sonarqube.oracleDriver on ${unit} if and only if using Oracle.";
      }
      {
        assertion =
          lib.isString database
          && builtins.match ".*[?&;][a-z]*password[ ]*=.*" (lib.toLower database) == null
          && builtins.match "jdbc:oracle:[^:]+:[^@]+/.*@.*" database == null;
        message = "Use the secret setting sonar.jdbc.password on ${unit}. Keep the password out of sonar.jdbc.url.";
      }
      {
        assertion = lib.all (field: builtins.match "[A-Za-z0-9_.-]+" field != null && (!sensitive field || isSecret settings.${field})) (lib.attrNames settings);
        message = "Use property names and secret references for passwords, passcodes, tokens and secrets in idr.sonarqube.settings of ${unit}.";
      }
      {
        assertion = conflicts == [];
        message = "SonarQube service ${unit} manages these settings itself: ${lib.concatStringsSep ", " conflicts}.";
      }
      {
        assertion = lib.isString context && builtins.match "(/[A-Za-z0-9_.~-]+)*" context != null;
        message = "Set sonar.web.context on ${unit} to an empty string or a path such as /sonar.";
      }
      {
        assertion = lib.elem settings."sonar.search.host" ["127.0.0.1" "::1" "localhost"] && toString cfg.port != toString (settings."sonar.search.port" or 9001);
        message = "Keep SonarQube ${unit}'s search listener on loopback and give it a port distinct from the HTTP port.";
      }
    ];

    idr.sonarqube.settings = {
      "sonar.search.host" = mkDefault "::1";
      "sonar.telemetry.enable" = mkDefault false;
      "sonar.updatecenter.activate" = mkDefault false;
    };
    idr.secrets-used = passwords ++ lib.attrValues credentials;
    idr.secrets-reloads = lib.mkIf rotating (map (s: s.reloadTarget) passwords);
    idr.secrets-restarts = lib.unique (map (s: s.restartTarget) (lib.attrValues credentials));

    process.argv = [
      "${package.jdk}/bin/java"
      "-jar"
      "${runtime}/lib/sonar-application-${package.version}.jar"
      "-Dsonar.log.console=true"
    ];
    systemd.service = {
      description = "SonarQube Community Build ${unit}";
      wants = [admin.restartTarget];
      after = [admin.restartTarget];
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        RuntimeDirectory = instance;
        RuntimeDirectoryMode = "0700";
        WorkingDirectory = runtime;
        # Sonar derives its home from the canonical path of the application
        # JAR. A symlink would make it read the empty config in the store.
        BindReadOnlyPaths = map (path: "${package}/${path}:${runtime}/${path}") ["lib" "bin" "web" "jres" "security" "elasticsearch"];
        LoadCredential = lib.optional (!rotating) "admin:${admin.path}" ++ lib.mapAttrsToList (field: secret: "setting-${field}:${secret.path}") credentials;
        SupplementaryGroups = lib.mkIf rotating (map (s: s.group) passwords);
        ExecStartPre =
          [("${configure} ${template} " + lib.concatStringsSep " " (lib.attrNames credentials))]
          ++ lib.imap0 (i: extension "plugins/${toString i}") cfg.plugins
          ++ lib.optional (cfg.oracleDriver != null) (extension "jdbc-driver/oracle/ojdbc" cfg.oracleDriver);
        ExecStartPost = [reconcile];
        ExecReload = lib.mkIf rotating [reconcile];
        # The launcher drains the compute engine before stopping search.
        KillMode = "mixed";
        SuccessExitStatus = [143];
        TimeoutStartSec = mkDefault "15min";
        TimeoutStopSec = mkDefault "5min";
        RestartSec = 10;
        PrivateTmp = true;
        MemoryDenyWriteExecute = false;
        # HotSpot sets ownership of its attach socket to the effective UID
        # and GID before Elasticsearch can load its entitlement agent.
        SystemCallFilter = config.idr.preset.systemCallFilter ++ ["chown" "fchownat"];
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
        AmbientCapabilities = lib.optional (cfg.port < 1024) "CAP_NET_BIND_SERVICE";
      };
    };
  };
}
