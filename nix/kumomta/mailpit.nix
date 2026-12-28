top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.mailpit;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  instance = "mailpit-" + builtins.substring 0 16 (builtins.hashString "sha256" unit);
  inherit (cfg.retention) maxAge maxMessages;
in {
  _class = "service";
  key = toString ./mailpit.nix;
  imports = [(lib.modules.importApply ./oidc.nix top) top.self.modules.service.preset top.self.modules.service.envoy-gateways];

  options.idr.mailpit = {
    smtpPort = mkOption {
      type = types.port;
      default = 1025;
      description = "SMTP port for captured mail.";
    };
    httpPort = mkOption {
      type = types.port;
      default = 8025;
      description = "HTTP port of the Mailpit UI and API.";
    };
    retention = {
      maxMessages = mkOption {
        type = types.nullOr types.ints.positive;
        default = 100000;
        description = "Number of newest messages to keep, or null for no count limit.";
      };
      maxAge = mkOption {
        type = types.nullOr (types.strMatching "[1-9][0-9]*[hd]");
        default = "30d";
        description = "Age at which Mailpit prunes mail, in hours or days, or null for no age limit.";
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Mailpit service ${unit} needs a private network namespace. Set idr.mesh.id or use idr.network.join outside the mesh.";
      }
      {
        assertion = config.idr.mesh.enable || cfg.oidc == null;
        message = "Mailpit service ${unit} needs the mesh to publish the inbox through an OIDC ingress.";
      }
      {
        assertion = cfg.httpPort != cfg.smtpPort;
        message = "Mailpit needs distinct SMTP and HTTP ports.";
      }
      {
        assertion =
          maxAge
          == null
          || (let
            digits = builtins.substring 0 (builtins.stringLength maxAge - 1) maxAge;
          in
            builtins.stringLength digits
            <= 7
            && lib.toInt digits
            <= (
              if lib.hasSuffix "h" maxAge
              then 2562047
              else 106751
            ));
        message = "Mailpit retention.maxAge exceeds the maximum duration of 2562047 hours or 106751 days.";
      }
    ];
    idr.stateDirectories.default = "/var/lib/private/${instance}";
    idr.mesh.healthChecks.ready.http = lib.mkIf config.idr.mesh.enable {
      port = cfg.httpPort;
      path = "/readyz";
    };
    process.argv =
      [
        (lib.getExe pkgs.mailpit)
        "--database"
        "/var/lib/${instance}/mailpit.db"
        "--smtp"
        "[::]:${toString cfg.smtpPort}"
        "--listen"
        "[::]:${toString cfg.httpPort}"
        "--disable-version-check"
        "--smtp-disable-rdns"
        "--smtp-max-recipients"
        "2147483647"
        "--max-message-size"
        "0"
        "--max"
        (
          if maxMessages == null
          then "0"
          else toString maxMessages
        )
      ]
      ++ lib.optionals (maxAge != null) ["--max-age" maxAge];
    systemd.service.serviceConfig = {
      DynamicUser = true;
      User = instance;
      StateDirectory = instance;
      StateDirectoryMode = "0700";
      Restart = "always";
      AmbientCapabilities = lib.optional (lib.min cfg.smtpPort cfg.httpPort < 1024) "CAP_NET_BIND_SERVICE";
    };
  };
}
