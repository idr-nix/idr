top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkOption types;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.jellyfin;
  inherit (cfg) runtime;
  unit = config.systemd.unitName;
  mesh = config.idr.mesh;

  # The form to which Jellyfin normalizes its BaseUrl.
  configuredBase = toString (cfg.settings.network.BaseUrl or "");
  basePath =
    if lib.trim configuredBase == ""
    then ""
    else lib.removeSuffix "/" (lib.optionalString (!lib.hasPrefix "/" configuredBase) "/" + configuredBase);

  argv =
    [
      # At level Information, this category logs the access token of every
      # session that logs out, including the initial setup's. Systemd accepts
      # no dots in a variable's name, so env sets it. The package's Bash
      # wrapper passes it on.
      (lib.getExe' pkgs.coreutils "env")
      "JELLYFIN_Serilog__MinimumLevel__Override__Emby.Server.Implementations.Session.SessionManager=Warning"
      (lib.getExe cfg.package)
      "--datadir"
      runtime.state
      "--configdir"
      "${runtime.state}/config"
      "--logdir"
      "${runtime.state}/log"
      "--cachedir"
      runtime.cache
    ]
    ++ cfg.extraArgs;

  # Jellyfin refuses a repeated option, and the package's wrapper already
  # passes ffmpeg and webdir. The last two would act again at every start.
  reserved = ["datadir" "configdir" "logdir" "cachedir" "ffmpeg" "webdir" "mode" "restore-archive"];
  isReserved = arg:
    builtins.match "-[dclCw].*" arg
    != null
    || lib.any (name: arg == "--${name}" || lib.hasPrefix "--${name}=" arg) reserved;
  conflicts = lib.filter isReserved cfg.extraArgs;

  start = pkgs.writers.writeNu "jellyfin-start" (builtins.readFile ./start.nu);
  plan = pkgs.writeText "${runtime.instance}.json" (builtins.toJSON {
    inherit argv;
    inherit (cfg) bootstrap prepare;
    url = runtime.localUrl;
    curl = lib.getExe pkgs.curl;
    kill = lib.getExe' pkgs.coreutils "kill";
  });
  step = name: config.systemd.lib.escapeSystemdExecArgs [start name plan];

  runtimeOption = description:
    mkOption {
      type = types.str;
      internal = true;
      readOnly = true;
      inherit description;
    };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (lib.modules.importApply ./storage.nix top)
    (lib.modules.importApply ./configuration.nix top)
    (lib.modules.importApply ./ingress.nix top)
    (lib.modules.importApply ./telemetry.nix top)
  ];

  options.idr.jellyfin = {
    package = mkOption {
      type = types.package;
      default = pkgs.jellyfin;
      defaultText = lib.literalExpression "pkgs.jellyfin";
      example = lib.literalExpression "pkgs.jellyfin.override { jellyfin-ffmpeg = pkgs.jellyfin-ffmpeg.override { ffmpeg_8-full = pkgs.ffmpeg_8-full.override { withUnfree = true; }; }; }";
      description = ''
        Jellyfin server package. Its wrapper selects FFmpeg and the web
        client, so override the package to replace either.
      '';
    };
    port = mkOption {
      type = types.port;
      default = 8096;
      description = "HTTP port in the service's private network namespace.";
    };
    extraArgs = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["--nowebclient"];
      description = ''
        Additional command line arguments of the server. The module sets the
        directories, and the package sets FFmpeg and the web client.
      '';
    };

    prepare = mkOption {
      type = types.listOf types.path;
      default = [];
      internal = true;
      description = ''
        Programs that write the native configuration while the server is
        stopped, and the phase, `bootstrap` or `serve`, to `jellyfin-phase`
        in the runtime directory. They run again after the initial setup.
      '';
    };
    bootstrap = mkOption {
      type = types.path;
      internal = true;
      description = "Idempotent program that configures the running server through its local API.";
    };

    runtime = {
      instance = runtimeOption "Name of this instance's directories.";
      state = runtimeOption "Jellyfin's data directory.";
      cache = runtimeOption "Jellyfin's cache directory.";
      directory = runtimeOption "Runtime directory of the service.";
      basePath = runtimeOption "Normalized BaseUrl: empty, or a path with a leading and no trailing slash.";
      localUrl = runtimeOption "URL of the server inside its namespace, without a trailing slash.";
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give Jellyfin ${unit} a private namespace with idr.mesh.id or idr.network.join. Only trusted programs may share its loopback.";
      }
      {
        assertion = conflicts == [];
        message = "Remove these arguments from idr.jellyfin.extraArgs of ${unit}: ${lib.concatStringsSep " " conflicts}. The module or the package sets them, or they are not for a permanent service.";
      }
    ];

    idr.jellyfin.runtime = {
      inherit basePath;
      instance = "jellyfin-${unit}";
      state = cfg.stateRoot;
      cache = "/var/cache/${runtime.instance}";
      directory = "/run/${runtime.instance}";
      localUrl = "http://127.0.0.1:${toString cfg.port}${basePath}";
    };

    # The server that runs during migrations answers /health with status 200
    # but /System/Ping with 503. Only /health covers the database.
    idr.mesh.healthChecks = lib.mkIf mesh.enable (lib.mapAttrs (_: path: {
        http = {
          host = "127.0.0.1";
          inherit (cfg) port;
          path = "${basePath}${path}";
        };
        timeoutSeconds = mkDefault 5;
      }) {
        ready = "/System/Ping";
        database = "/health";
      });

    process.argv = argv;
    systemd.service = {
      description = "Jellyfin ${unit}";
      environment = {
        HOME = runtime.state;
        XDG_CACHE_HOME = runtime.cache;
      };
      serviceConfig = {
        Type = "exec";
        RuntimeDirectory = runtime.instance;
        RuntimeDirectoryMode = "0700";
        CacheDirectory = runtime.instance;
        CacheDirectoryMode = "0700";
        # The state directory may not exist yet when the first ExecStartPre
        # command runs on shared storage.
        WorkingDirectory = runtime.directory;
        ExecStartPre = [(step "prepare")];
        ExecStartPost = [
          (step "ready")
          (config.systemd.lib.escapeSystemdExecArgs [cfg.bootstrap])
        ];
        Restart = "on-failure";
        RestartSec = 5;
        SuccessExitStatus = [143];
        # An upgrade migrates the whole library database before it serves.
        TimeoutStartSec = mkDefault "1h";
        TimeoutStopSec = mkDefault "2min";
        PrivateTmp = true;
        # The .NET runtime compiles to memory that it then executes.
        MemoryDenyWriteExecute = false;
        # Jellyfin lists and watches network interfaces through netlink.
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
        AmbientCapabilities = lib.optional (cfg.port < 1024) "CAP_NET_BIND_SERVICE";
      };
    };
  };
}
