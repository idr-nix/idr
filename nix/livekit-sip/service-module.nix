top: {
  config,
  lib,
  name,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isSecret;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  cfg = config.idr.livekit-sip;
  mesh = config.idr.mesh;
  inherit (cfg) settings replicas;
  unit = config.systemd.unitName or name;
  runtime = "idr-livekit-sip-${unit}";
  file = "/run/${runtime}/sip.json";
  checker = lib.getExe' top.self.packages.${system}.livekit-sip "idr-livekit-sip-check";
  inherit
    (top.idr-lib.types.jsonMergedBy {
      description = "list of LiveKit SIP configuration values";
      atomTypes = [top.idr-lib.types.settingsSecret];
      key = _: null;
    })
    json
    ;
  rendered = import ../livekit/render-settings.nix {
    inherit top lib pkgs unit settings;
    name = "livekit-sip";
  };
  verified = pkgs.runCommand "livekit-sip-verified" {} ''
    ${checker} validate ${rendered.placeholders}
    touch "$out"
  '';

  redis = settings.redis or {};
  health = settings.health_port;
  # SIP auto-discovery needs a non-loopback IPv4 address.
  discover = (settings.nat_1_to_1_ip or "") == "" && (settings.local_net or "") == "";
  # Zero selects the default advertised port or, for a listener, the
  # advertised port.
  portOr = port: fallback:
    if port == 0
    then fallback
    else port;
  tls = settings.tls or {};
  sipPort = portOr (settings.sip_port_listen or 0) (portOr settings.sip_port 5060);
  tlsPort = portOr (tls.port_listen or 0) (portOr (tls.port or 0) 5061);
  ports =
    [sipPort]
    ++ lib.optional (settings ? tls) tlsPort
    ++ lib.filter (port: port != 0) [health (settings.pprof_port or 0) (settings.prometheus_port or 0)];
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (lib.modules.importApply ./telemetry.nix top)
  ];

  options.idr.livekit-sip = {
    package = mkOption {
      type = types.package;
      default = top.self.packages.${system}.livekit-sip;
      defaultText = lib.literalExpression "inputs.idr.packages.\${system}.livekit-sip";
      description = "Package providing livekit-sip.";
    };
    settings = mkOption {
      type = types.submodule {freeformType = types.attrsOf json;};
      default = {};
      apply = raw:
        {
          sip_port = 5060;
          rtp_port = "10000-20000";
          use_external_ip = false;
          health_port = 8080;
        }
        // lib.optionalAttrs config.idr.telemetry.collecting {prometheus_port = 6790;}
        // top.idr-lib.mapSettingsSecrets lib.id raw;
      description = ''
        LiveKit SIP's native configuration. A secret supplies a value at
        startup, or the path to its credential in fields ending in `_file`.
        The SIP port defaults to 5060, RTP to 10000–20000 and the health
        check to 8080. With monitoring, Prometheus defaults to port 6790.
      '';
    };
    replicas = {
      enable = lib.mkEnableOption "mesh peering and rolling restarts for LiveKit SIP replicas";
      psk = mkOption {
        type = types.nullOr top.idr-lib.types.secret;
        default = null;
        description = "WireGuard preshared key shared by replicas of this bridge.";
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "LiveKit SIP on ${unit} needs a private namespace. Set idr.mesh.id or use idr.network.join outside the mesh.";
      }
      {
        assertion = !replicas.enable || (mesh.enable && replicas.psk != null && !mesh.singleton.enable);
        message = "idr.livekit-sip.replicas on ${unit} needs the mesh and a psk and cannot use a mesh singleton.";
      }
      {
        assertion =
          if (redis.sentinel_addresses or []) != []
          then (redis.sentinel_master_name or "") != ""
          else (redis.address or "") != "" || (redis.cluster_addresses or []) != [];
        message = "idr.livekit-sip.settings.redis on ${unit} needs address, cluster_addresses or sentinel_addresses with sentinel_master_name.";
      }
      {
        assertion = lib.all (s: isSecret s || s == null || s == "") [
          (settings.api_secret or null)
          (redis.password or null)
          (redis.sentinel_password or null)
        ];
        message = "Supply LiveKit SIP API secrets and Redis passwords on ${unit} as secret references or SOPS sources.";
      }
      {
        assertion = lib.all (types.ints.between 1 65535).check ports && lib.allUnique ports && types.port.check settings.sip_port && types.port.check (tls.port or 0);
        message = "Use distinct SIP, TLS, health, Prometheus and profiling listener ports in 1..65535 on ${unit}.";
      }
      {
        assertion = !(settings ? tls) || (tls.certs or []) != [];
        message = "idr.livekit-sip.settings.tls on ${unit} needs certs with cert_file and key_file.";
      }
    ];

    idr.secrets-used = rendered.secrets ++ lib.optional (replicas.psk != null) replicas.psk;
    idr.secrets-restarts = rendered.restartTargets;
    process.argv = [(lib.getExe cfg.package) "--config" file];
    systemd.service = {
      description = "LiveKit SIP bridge ${unit}";
      restartTriggers = lib.optional (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) verified;
      serviceConfig = {
        DynamicUser = true;
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0700";
        UMask = "0077";
        LoadCredential = rendered.credentials;
        ExecStartPre = [(rendered.render file)];
        # SIGTERM waits for calls. Allow the full 24-hour upstream call
        # limit plus time for ringing and cleanup.
        TimeoutStopSec = lib.mkDefault "24h 10min";
        # Configuration and startup errors can exit with status 0.
        Restart = "always";
        RestartSec = "5s";
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
      };
    };

    idr.network.ipv4.enable = lib.mkIf (!mesh.enable) (lib.mkDefault discover);
    idr.mesh = lib.mkIf mesh.enable {
      # The gateway relays media to the source of the SIP messages.
      ipv4Placeholder = lib.mkDefault discover;
      startupCheck = lib.mkIf (health > 0) (lib.mkDefault [
        (lib.getExe pkgs.curl)
        "--silent"
        "--fail"
        "--noproxy"
        "*"
        "--max-time"
        "2"
        "http://[::1]:${toString health}/"
      ]);
      # The SIP application's own probe, when present, also checks the
      # listener on the gateway-facing address.
      healthChecks.sip = lib.mkOverride 1100 (
        if health > 0
        then {http.port = health;}
        else {
          tcp = {
            port = sipPort;
            host = lib.defaultTo "::1" (top.idr-lib.listenerAddress (settings.listen_ip or ""));
          };
        }
      );
      healthChecks.livekit-sip-redis = lib.mkDefault {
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
