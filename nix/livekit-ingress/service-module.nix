top: {
  config,
  lib,
  name,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  cfg = config.idr.livekit-ingress;
  mesh = config.idr.mesh;
  inherit (cfg) settings replicas;
  unit = config.systemd.unitName or name;
  # Each handler creates a Unix socket below TMPDIR and its resource ID.
  runtime =
    "idr-livekit-ingress-"
    + (
      if lib.stringLength unit <= 32
      then unit
      else top.idr-lib.shortHash 32 unit
    );
  file = "/run/${runtime}/ingress.json";
  checker = lib.getExe' top.self.packages.${system}.livekit-ingress "idr-livekit-ingress-check";
  inherit
    (top.idr-lib.types.jsonMergedBy {
      description = "list of LiveKit Ingress configuration values";
      atomTypes = [top.idr-lib.types.settingsSecret];
      key = _: null;
    })
    json
    ;

  ice = import ../livekit/rtc.nix {inherit config lib pkgs;};
  defaults = raw: let
    supplied = top.idr-lib.mapSettingsSecrets lib.id raw;
    rtc = supplied.rtc_config or {};
  in
    lib.recursiveUpdate ({
        rtmp_port = 1935;
        whip_port = 8080;
        health_port = 8081;
        http_relay_port = 9090;
        block_internal_srt_pull = true;
        rtc_config =
          lib.optionalAttrs ((rtc.port_range_start or 0) == 0) {udp_port = 7885;}
          // ice.defaults rtc;
      }
      // lib.optionalAttrs config.idr.telemetry.collecting {prometheus_port = 6792;})
    supplied;
  rendered = import ../livekit/render-settings.nix {
    inherit top lib pkgs unit settings;
    name = "livekit-ingress";
  };
  setAddress = pkgs.writers.writeNu "idr-livekit-ingress-address" ''
    ${ice.addressScript}
    def main [file: path] {
      let settings = open --raw $file | from json
      $settings | upsert rtc_config.node_ip (node-address) | to json --raw | save --force $file
    }
  '';
  verified = pkgs.runCommand "livekit-ingress-verified" {} ''
    ${checker} validate ${rendered.placeholders}
    touch "$out"
  '';
  redis = settings.redis or {};
  # Zero selects the upstream default. Only -1 disables a publishing listener.
  portOr = port: fallback:
    if port == 0
    then fallback
    else port;
  whip = portOr settings.whip_port 8080;
  rtmp = portOr settings.rtmp_port 1935;
  automaticAddress = whip > 0 && ice.automatic settings.rtc_config;
  ports =
    [(portOr settings.http_relay_port 9090)]
    ++ lib.filter (port: port != -1) [whip rtmp]
    ++ lib.filter (port: port != 0) [
      settings.health_port
      (settings.debug_handler_port or 0)
      (settings.prometheus_port or 0)
    ]
    ++ lib.optional (whip > 0 && (settings.rtc_config.tcp_port or 0) != 0) settings.rtc_config.tcp_port;
  # WHIP serves both health endpoints as well. Check its listener directly:
  # a failed WHIP bind can leave the rest of the process running.
  health =
    if whip > 0
    then whip
    else settings.health_port;
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (lib.modules.importApply ./telemetry.nix top)
  ];

  options.idr.livekit-ingress = {
    package = mkOption {
      type = types.package;
      default = top.self.packages.${system}.livekit-ingress;
      defaultText = lib.literalExpression "inputs.idr.packages.\${system}.livekit-ingress";
      description = "Package providing the ingress server and its handlers.";
    };
    settings = mkOption {
      type = types.submodule {freeformType = types.attrsOf json;};
      default = {};
      apply = defaults;
      description = ''
        LiveKit Ingress's native settings. Secret references supply values
        at startup, or credential paths for fields ending in `_file`.
        Defaults are 1935 for RTMP, 8080 for WHIP, 7885 for its UDP mux,
        8081 for health, 9090 for the internal relay and, with monitoring,
        6792 for Prometheus. WHIP advertises the mesh address or, outside
        the mesh, the namespace's IPv6 address by default. SRT pulls
        block internal addresses by default.
      '';
    };
    replicas = {
      enable = lib.mkEnableOption "mesh peering and rolling restarts for LiveKit Ingress replicas";
      psk = mkOption {
        type = types.nullOr top.idr-lib.types.secret;
        default = null;
        description = "WireGuard preshared key shared by replicas of this Ingress service.";
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "LiveKit Ingress on ${unit} needs a private namespace. Set idr.mesh.id or use idr.network.join outside the mesh.";
      }
      {
        assertion = !replicas.enable || (mesh.enable && replicas.psk != null && !mesh.singleton.enable);
        message = "idr.livekit-ingress.replicas on ${unit} needs the mesh and a psk and cannot use a mesh singleton.";
      }
      {
        assertion =
          if (redis.sentinel_addresses or []) != []
          then (redis.sentinel_master_name or "") != ""
          else (redis.address or "") != "" || (redis.cluster_addresses or []) != [];
        message = "idr.livekit-ingress.settings.redis on ${unit} needs address, cluster_addresses or sentinel_addresses with sentinel_master_name.";
      }
      {
        assertion = lib.all (s: top.idr-lib.isSecret s || s == null || s == "") [
          (settings.api_secret or null)
          (redis.password or null)
          (redis.sentinel_password or null)
        ];
        message = "Supply Ingress API secrets and Redis passwords on ${unit} as secret references or SOPS sources.";
      }
      {
        assertion = lib.all (types.ints.between 1 65535).check ports && lib.allUnique ports;
        message = "Use distinct TCP listener ports in 1..65535 on ${unit}. Set rtmp_port or whip_port to -1 to disable that listener.";
      }
    ];

    idr.secrets-used = rendered.secrets ++ lib.optional (replicas.psk != null) replicas.psk;
    idr.secrets-restarts = rendered.restartTargets;
    idr.network.restartOnAddressChange = lib.mkDefault (mesh.enable && automaticAddress);
    process.argv = [(lib.getExe cfg.package) "--config" file];
    systemd.service = {
      description = "LiveKit Ingress worker ${unit}";
      restartTriggers = lib.optional (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) verified;
      environment = {
        TMPDIR = "/run/${runtime}";
        XDG_CACHE_HOME = "/run/${runtime}/cache";
      };
      serviceConfig = {
        DynamicUser = true;
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0700";
        UMask = "0077";
        LoadCredential = rendered.credentials;
        ExecStartPre = [(rendered.render file)] ++ lib.optional automaticAddress "${setAddress} ${file}";
        # The server drains its sessions. SIGTERM to a handler interrupts it.
        KillMode = "mixed";
        TimeoutStopSec = lib.mkDefault "infinity";
        Restart = "always";
        RestartSec = "5s";
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
      };
    };
    idr.mesh = lib.mkIf mesh.enable {
      startupCheck = lib.mkIf (health > 0) (lib.mkDefault [
        (lib.getExe pkgs.curl)
        "--silent"
        "--fail"
        "--noproxy"
        "*"
        "--max-time"
        "2"
        "http://[::1]:${toString health}/health"
      ]);
      healthChecks.livekit-ingress = lib.mkIf (health > 0) (lib.mkDefault {
        http = {
          port = health;
          path = "/health";
        };
      });
      # At capacity a worker still handles WHIP session control. Envoy
      # checks /availability separately for new publications.
      healthChecks.livekit-ingress-capacity = lib.mkIf (health > 0) (lib.mkDefault {
        http = {
          port = health;
          path = "/availability";
        };
        required = false;
      });
      healthChecks.livekit-ingress-redis = lib.mkDefault {
        exec = [checker "redis" file];
        intervalSeconds = 10;
        timeoutSeconds = 3;
        failureThreshold = 2;
        successThreshold = 1;
      };
      rolling = lib.mkIf replicas.enable {
        enable = lib.mkDefault true;
        wait = lib.mkDefault 10;
      };
      peers = lib.mkIf replicas.enable {
        ${mesh.id}.psk = replicas.psk;
      };
    };
  };
}
