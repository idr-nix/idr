top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkOption types;
  inherit (top.idr-lib) isSecret;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.pdns;
  inherit (cfg) settings;
  unit = config.systemd.unitName;
  instance = "pdns-${unit}";
  runtime = "/run/${instance}";
  state = "/var/lib/${instance}";
  server = lib.getExe' cfg.package "pdns_server";
  switch = types.either types.bool (types.enum ["yes" "no" "on" "off"]);
  port = types.coercedTo (types.strMatching "[0-9]+") lib.toInt (types.ints.between 1 65535);
  enabled = value: !lib.elem value [false "off" "no"];
  api = enabled settings.api;
  web = api || enabled settings.webserver;
  address = settings.webserver-address;
  socket = lib.hasPrefix "/" address;
  http = web && !socket;

  protected = field: value:
    !(lib.hasSuffix "-password" field || lib.hasSuffix "-secret" field)
    || isSecret value
    || value == ""
    || (field == "edns-cookie-secret" && value == "random");
  render = value:
    if isSecret value
    then null
    else if lib.isBool value
    then lib.boolToYesNo value
    else if lib.isList value
    then lib.concatMapStringsSep "," toString value
    else toString value;
  effective = lib.filterAttrs (_: value: value != null) settings;
  # Namespace addresses depend on which units are enabled. Discover the
  # units' secret dependencies without evaluating those addresses.
  addressSetting = field:
    builtins.match ".*-(host|address|ips|notify)|allow-.*-from|resolver|trusted-notification-proxy|carbon-server" field != null;
  secretSettings = lib.filterAttrs (field: value: !addressSetting field && isSecret value) settings;
  configure = pkgs.writers.writeNu "pdns-configure" (builtins.readFile ./configure.nu);
  template = pkgs.writeTextFile {
    name = "pdns-settings.json";
    text = builtins.toJSON (lib.mapAttrs (_: render) effective);
    checkPhase = lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''
      ${configure} "$target" "$PWD" --validate
      ${server} --config-dir="$PWD" --config=check
    '';
  };
  reserved = ["chroot" "config" "config-dir" "config-name" "control-console" "daemon" "guardian" "no-config" "setgid" "setuid" "socket-dir" "write-pid"];
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "PostgreSQL accepts one password per role. Give PowerDNS ${unit} a second login before retiring the first."
      (lib.attrValues (lib.filterAttrs (name: _: builtins.match "gpgsql(-.+)?-password" name != null) secretSettings)))
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (lib.modules.importApply ./database.nix {inherit top state runtime;})
    (lib.modules.importApply ./provision.nix {inherit top state runtime;})
    (lib.modules.importApply ./telemetry.nix (http && enabled settings.webserver))
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${instance}";};})
  ];

  options.idr.pdns = {
    package = lib.mkPackageOption pkgs "pdns" {};
    settings = mkOption {
      default = {};
      description = ''
        Native PowerDNS Authoritative Server settings. Booleans give yes or no
        and lists become comma-separated values. A secret supplies the file
        path for a Lua script or bind-config and its single-line contents for
        other settings. The module manages process and control socket options.
      '';
      type = types.submodule {
        freeformType = types.lazyAttrsOf (types.nullOr (types.oneOf [
          types.str
          types.path
          types.bool
          types.int
          types.float
          (types.listOf (types.either types.str types.int))
          top.idr-lib.types.settingsSecret
        ]));
        options = {
          launch = mkOption {
            type = types.either types.nonEmptyStr (types.nonEmptyListOf types.nonEmptyStr);
            description = "Backend names, optionally with instance suffixes. Defaults to gsqlite3, or gpgsql with a PostgreSQL client.";
          };
          local-port = mkOption {
            type = port;
            default = 53;
            description = "Default TCP and UDP port for authoritative DNS queries.";
          };
          api = mkOption {
            type = switch;
            default = false;
            description = "Enable the local REST API. Zone provisioning turns this on.";
          };
          api-key = mkOption {
            type = types.nullOr top.idr-lib.types.secret;
            default =
              if api
              then {exec = pkgs.writers.writeNu "pdns-api-key" "random chars --length 64 | save $env.out";}
              else null;
            defaultText = lib.literalMD "A generated secret when the REST API is enabled, otherwise null.";
            description = "Authentication key for the REST API.";
          };
          webserver = mkOption {
            type = switch;
            default = api || config.idr.telemetry.collecting;
            defaultText = lib.literalMD "Enabled with the REST API or telemetry collection.";
            description = "Serve the PowerDNS web interface and Prometheus metrics.";
          };
          webserver-address = mkOption {
            type = types.nonEmptyStr;
            default = "127.0.0.1";
            description = "Loopback address or Unix socket path for the private web server.";
          };
          webserver-port = mkOption {
            type = port;
            default = 8081;
            description = "TCP port of the private web server.";
          };
        };
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give PowerDNS ${unit} a private network namespace using idr.mesh.id or idr.network.join.";
      }
      {
        assertion = lib.all (field: builtins.match "[a-zA-Z0-9][a-zA-Z0-9_.-]*" field != null && !lib.elem field reserved) (lib.attrNames settings);
        message = "PowerDNS ${unit} needs valid native setting names and manages these settings itself: ${lib.concatStringsSep ", " reserved}.";
      }
      {
        assertion = lib.all (field: !addressSetting field || !isSecret effective.${field}) (lib.attrNames effective);
        message = "Keep PowerDNS addresses on ${unit} in settings, outside credentials.";
      }
      {
        assertion = lib.all (field: protected field effective.${field}) (lib.attrNames effective);
        message = "Use secret references for PowerDNS passwords and secrets on ${unit}.";
      }
      {
        assertion = !api || settings.api-key != null;
        message = "PowerDNS ${unit} needs an API key. Omit api-key to generate one.";
      }
      {
        assertion = !http || lib.elem address ["127.0.0.1" "::1"];
        message = "Bind the PowerDNS web server of ${unit} to loopback or a private Unix socket.";
      }
    ];

    idr.pdns.settings.security-poll-suffix = mkDefault "";
    idr.secrets-used = lib.attrValues secretSettings;
    idr.secrets-restarts = lib.unique (map (secret: secret.restartTarget) (lib.attrValues secretSettings));
    idr.mesh.healthChecks.pdns.exec = lib.mkIf config.idr.mesh.enable [(lib.getExe' cfg.package "pdns_control") "--socket-dir=${runtime}" "rping"];

    process.argv = [server "--config-dir=${runtime}" "--socket-dir=${runtime}" "--guardian=no" "--daemon=no" "--disable-syslog" "--log-timestamp=no" "--write-pid=no"];
    systemd.service = {
      description = "PowerDNS Authoritative Server ${unit}";
      serviceConfig = {
        DynamicUser = true;
        Type = "notify";
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        WorkingDirectory = state;
        RuntimeDirectory = instance;
        RuntimeDirectoryMode = "0700";
        UMask = "0077";
        ExecStartPre = lib.mkBefore ["${configure} ${template} ${runtime}"];
        LoadCredential = lib.mapAttrsToList (field: secret: "${field}:${secret.path}") secretSettings;
        AmbientCapabilities = lib.optional (settings.local-port < 1024 || (http && settings.webserver-port < 1024)) "CAP_NET_BIND_SERVICE";
        RestartSec = 5;
      };
    };
  };
}
