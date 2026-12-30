top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) literalExpression mkDefault mkIf mkOption types;
  inherit (config.idr) mesh;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  format = import ./format.nix top;
  unit = config.systemd.unitName;
  cfg = config.idr.clamav;
  inherit (cfg) instance;
  configFile = "/run/${instance}/clamd.conf";
  clamdscan = lib.getExe' cfg.package "clamdscan";
  tcp = mesh.enable && cfg.clients != {};

  group = cfg.settings.LocalSocketGroup or null;
  groupValid = group == null || lib.isString group || lib.isInt group;

  reserved = ["DatabaseDirectory" "Foreground" "LocalSocket" "PidFile" "TCPAddr" "TCPSocket" "User"];
  reservedNames = map lib.toLower reserved;
  names = lib.attrNames cfg.settings;

  finalSettings =
    {
      EnableShutdownCommand = false;
      EnableReloadCommand = false;
      # Otherwise content that a limit left unscanned is reported as OK.
      AlertExceedsMax = true;
      LocalSocketMode =
        if group == null
        then "600"
        else "660";
    }
    // lib.filterAttrs (_: value: value != null && value != []) cfg.settings
    // {
      DatabaseDirectory = cfg.databaseDir;
      Foreground = true;
      LocalSocket = cfg.socket;
    }
    // lib.optionalAttrs tcp {
      TCPSocket = cfg.port;
      TCPAddr = "::";
    };
  rendered = format.mk {
    inherit pkgs;
    inherit (cfg) package;
    program = "clamd";
    settings = finalSettings;
  };

  # Lets clamdscan reach the socket without reading the private configuration.
  clientConfig = pkgs.writeText "clamdscan.conf" ''
    LocalSocket ${cfg.socket}
  '';
  # Systemd keeps waiting for ExecStartPost after the main process exits, so
  # the script stops by itself when clamd fails to start.
  waitReady = pkgs.writers.writeNu "clamav-wait-ready" ''
    def main [clamdscan: path, config: path] {
      let process = $"/proc/($env.MAINPID)"
      loop {
        let result = ^$clamdscan $"--config-file=($config)" --ping 1 | complete
        if $result.exit_code == 0 { return }
        if not ($process | path exists) {
          error make --unspanned {msg: "clamd exited before it was ready"}
        }
        sleep 500ms
      }
    }
  '';
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    (lib.modules.importApply ../mesh/service-module.nix top)
    (lib.modules.importApply ./feed.nix {inherit top;})
    (lib.modules.importApply ./clients.nix top)
    (lib.modules.importApply ./telemetry.nix top)
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${instance}";};})
  ];

  options.idr.clamav = {
    package = lib.mkPackageOption pkgs "clamav" {};
    port = mkOption {
      type = types.port;
      default = 3310;
      description = ''
        TCP port for the mesh applications in idr.clamav.clients. Without
        clients, clamd listens only on its UNIX socket.
      '';
    };
    settings = mkOption {
      inherit (format) type;
      default = {};
      example = literalExpression ''
        {
          MaxFileSize = "400M";
          DetectPUA = true;
          ExcludePUA = ["NetTool" "PWTool"];
        }
      '';
      description = ''
        Settings of clamd.conf under their upstream names. A list repeats the
        option, null or an empty list leaves it at its default, and a secret
        supplies its content at runtime. LocalSocketGroup gives a group of the
        machine access to the socket. LocalSocketMode defaults to 660 with that
        group and to 600 without it. EnableShutdownCommand and
        EnableReloadCommand default to false. AlertExceedsMax defaults to true,
        which reports content beyond a limit as detected instead of OK.
      '';
    };
    instance = mkOption {
      type = types.str;
      readOnly = true;
      default = "clamav-${unit}";
      defaultText = literalExpression ''"clamav-''${config.systemd.unitName}"'';
      description = "Name of the user, runtime directory and state directory of this ClamAV service.";
    };
    socket = mkOption {
      type = types.str;
      readOnly = true;
      default = "/run/${instance}/clamd.sock";
      defaultText = literalExpression ''"/run/''${config.idr.clamav.instance}/clamd.sock"'';
      description = "UNIX socket of clamd.";
    };
    databaseDir = mkOption {
      type = types.str;
      readOnly = true;
      default = "/var/lib/${instance}/db";
      defaultText = literalExpression ''"/var/lib/''${config.idr.clamav.instance}/db"'';
      description = "Directory of the signature databases that clamd loads.";
    };
  };

  config = {
    assertions = [
      {
        # Systemd refuses longer names for dynamic users.
        assertion = lib.stringLength instance <= 31;
        message = "Shorten the service name of ClamAV ${unit}: its user name ${instance} exceeds 31 characters.";
      }
      {
        assertion = lib.all (name: builtins.match "[A-Za-z][A-Za-z0-9]*" name != null) names;
        message = "Use the option names of clamd.conf in idr.clamav.settings of ClamAV ${unit}.";
      }
      {
        assertion = !lib.any (name: lib.elem (lib.toLower name) reservedNames) names;
        message = "ClamAV ${unit} manages these settings itself: ${lib.concatStringsSep ", " reserved}.";
      }
      {
        assertion = groupValid;
        message = "Give LocalSocketGroup of ClamAV ${unit} a single group name or ID, outside secrets.";
      }
      {
        assertion = (config.idr.dataDirs.default.path or null) != null;
        message = "Preserve the signature databases of ClamAV ${unit} with idr.dataDirs.default.path.";
      }
      {
        assertion = !tcp || !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give ClamAV ${unit} a private network namespace to serve idr.clamav.clients.";
      }
    ];

    idr.secrets-used = rendered.secrets;
    idr.secrets-restarts = rendered.restartTargets;

    idr.mesh = mkIf mesh.enable {
      instanceName = mkDefault {generate = true;};
      healthChecks.clamav.exec = [clamdscan "--config-file=${clientConfig}" "--ping" "1"];
    };

    process.argv = [(lib.getExe' cfg.package "clamd") "--foreground" "--config-file=${configFile}"];
    systemd.service = {
      description = "ClamAV ${unit}";
      environment.TZ = "UTC";
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        User = instance;
        RuntimeDirectory = instance;
        # Members of LocalSocketGroup reach the socket through the directory.
        # UMask keeps the other files in it private.
        RuntimeDirectoryMode = "0755";
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        UMask = "0077";
        # Streams and unpacked content can exceed the memory-backed default.
        PrivateTmp = true;
        LoadCredential = rendered.credentials;
        SupplementaryGroups = lib.optional (group != null && groupValid) (toString group);
        ExecStartPre = rendered.render configFile;
        ExecStartPost = ["${waitReady} ${clamdscan} ${clientConfig}"];
        # Loading the signatures can exceed the default timeout of systemd.
        TimeoutStartSec = mkDefault "10min";
        RestartSec = 5;
        # clamd changes the group of its socket, which needs no capability for
        # a supplementary group but a system call that the preset blocks.
        SystemCallFilter = mkIf (group != null) (config.idr.preset.systemCallFilter ++ ["chown" "fchownat"]);
        AmbientCapabilities = lib.optional (tcp && cfg.port < 1024) "CAP_NET_BIND_SERVICE";
      };
    };
  };
}
