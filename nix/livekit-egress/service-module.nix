top: {
  config,
  lib,
  name,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  cfg = config.idr.livekit-egress;
  inherit (cfg) settings replicas;
  unit = config.systemd.unitName or name;
  instance = "livekit-egress-${unit}";
  runtime = "/run/idr-${instance}";
  file = "${runtime}/egress.json";
  checker = lib.getExe' top.self.packages.${system}.livekit-egress "idr-livekit-egress-check";
  inherit
    (top.idr-lib.types.jsonMergedBy {
      description = "list of LiveKit Egress configuration values";
      atomTypes = [top.idr-lib.types.settingsSecret];
      key = _: null;
    })
    json
    ;
  rendered = import ../livekit/render-settings.nix {
    inherit top lib pkgs unit settings;
    name = "livekit-egress";
  };
  verified = pkgs.runCommand "livekit-egress-verified" {} ''
    ${checker} validate ${rendered.placeholders}
    touch "$out"
  '';
  redis = settings.redis or {};
  health = settings.health_port;
  # Template port zero selects the upstream default.
  template =
    if settings.template_port == 0
    then 7980
    else settings.template_port;
  ports = [template] ++ lib.filter (port: port != 0) [health (settings.debug_handler_port or 0) (settings.prometheus_port or 0)];
  storageSecrets = storage: [
    (storage.s3.secret or null)
    (storage.s3.session_token or null)
    (storage.s3.proxy_config.password or null)
    (storage.azure.account_key or null)
    (storage.gcp.credentials_json or null)
    (storage.gcp.proxy_config.password or null)
    (storage.alioss.secret or null)
    (storage.oci.private_key or null)
    (storage.oci.private_key_passphrase or null)
  ];
  secretValues =
    [
      (settings.api_secret or null)
      (settings.s3_assume_role_secret or null)
      (redis.password or null)
      (redis.sentinel_password or null)
    ]
    ++ lib.concatMap storageSecrets [(settings.storage or {}) (settings.backup or {}) (settings.debug or {})];

  # Egress and its handlers agree on this fixed IPC and working directory.
  # Resolve the link inside the service, where systemd maps its dynamic UID.
  home = pkgs.linkFarm "egress-home" [
    {
      name = "tmp";
      path = "/var/lib/${instance}-scratch";
    }
  ];
  # A private daemon starts on demand. The browser and GStreamer share
  # its null sinks. Pulse must resample Chrome's playback to the sink rate.
  pulse = pkgs.linkFarm "egress-pulse" {
    "client.conf" = pkgs.writeText "egress-client.conf" ''
      autospawn = yes
      daemon-binary = ${lib.getExe' pkgs.pulseaudio "pulseaudio"}
      extra-arguments = -n -L module-native-protocol-unix
    '';
    "daemon.conf" = pkgs.writeText "egress-daemon.conf" ''
      exit-idle-time = -1
      high-priority = no
      realtime-scheduling = no
      rlimit-nofile = -1
      resample-method = soxr-vhq
    '';
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.envoy-gateways
    top.self.modules.service.telemetry
    (lib.modules.importApply ./telemetry.nix top)
  ];

  options.idr.livekit-egress = {
    package = mkOption {
      type = types.package;
      default = top.self.packages.${system}.livekit-egress;
      defaultText = lib.literalExpression "inputs.idr.packages.\${system}.livekit-egress";
      description = "Package providing egress and its recording dependencies.";
    };
    settings = mkOption {
      type = types.submodule {freeformType = types.attrsOf json;};
      default = {};
      apply = raw:
        lib.recursiveUpdate ({
            health_port = 8080;
            template_port = 7980;
            enable_chrome_sandbox = true;
            # Keep Egress's two flags. Chromium otherwise suppresses AAAA
            # queries when it cannot route to a public IPv6 address.
            chrome_flags.enable-features = "NetworkService,NetworkServiceInProcess,EnableIPv6ReachabilityOverride";
          }
          // lib.optionalAttrs config.idr.telemetry.collecting {prometheus_port = 6789;})
        (top.idr-lib.mapSettingsSecrets lib.id raw);
      description = ''
        LiveKit Egress's native settings. A secret reference supplies its
        value at startup or the path to its credential in a field ending in
        `_file`. Chromium runs with its sandbox by default. The health and
        local template ports default to 8080 and 7980. With monitoring,
        Prometheus defaults to port 6789.
      '';
    };
    replicas = {
      enable = lib.mkEnableOption "mesh peering and rolling restarts for LiveKit Egress workers";
      psk = mkOption {
        type = types.nullOr top.idr-lib.types.secret;
        default = null;
        description = "WireGuard preshared key shared by workers of this Egress service.";
      };
    };
  };

  config = lib.mkMerge [
    (lib.optionalAttrs (options ? idr.stateDirectories) {
      idr.stateDirectories = {
        default = "/var/lib/private/${instance}";
        scratch = "/var/lib/private/${instance}-scratch";
      };
    })
    {
      assertions = [
        {
          assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
          message = "LiveKit Egress service ${unit} needs a private network namespace. Set idr.mesh.id on a mesh machine or idr.network.join outside the mesh.";
        }
        {
          assertion = !replicas.enable || (config.idr.mesh.enable && replicas.psk != null && !config.idr.mesh.singleton.enable);
          message = "idr.livekit-egress.replicas on ${unit} needs an enabled mesh, a psk and no mesh singleton.";
        }
        {
          assertion =
            if (redis.sentinel_addresses or []) != []
            then (redis.sentinel_master_name or "") != ""
            else (redis.address or "") != "" || (redis.cluster_addresses or []) != [];
          message = "idr.livekit-egress.settings.redis on ${unit} needs address, cluster_addresses or sentinel_addresses with sentinel_master_name.";
        }
        {
          assertion = lib.all (s: top.idr-lib.isSecret s || s == null || s == "") secretValues;
          message = "Supply Egress API secrets, Redis passwords and storage secrets on ${unit} as secret references or SOPS sources.";
        }
        {
          assertion = lib.all (types.ints.between 1 65535).check ports && lib.allUnique ports;
          message = "Use distinct LiveKit Egress template, health, Prometheus and debug listener ports in 1..65535 on ${unit}.";
        }
      ];

      idr.secrets-used = rendered.secrets ++ lib.optional (replicas.psk != null) replicas.psk;
      idr.secrets-restarts = rendered.restartTargets;
      process.argv = [(lib.getExe cfg.package) "--config" file];
      # Chromium creates these namespaces as an unprivileged user.
      idr.network.confine = lib.mkIf settings.enable_chrome_sandbox false;
      systemd.service = {
        description = "LiveKit Egress worker ${unit}";
        restartTriggers = lib.optional (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) verified;
        environment = {
          PULSE_CONFIG_PATH = "${pulse}";
          XDG_RUNTIME_DIR = runtime;
          XDG_CONFIG_HOME = "${runtime}/config";
          XDG_CACHE_HOME = "${runtime}/cache";
        };
        serviceConfig = {
          DynamicUser = true;
          RuntimeDirectory = "idr-${instance}";
          RuntimeDirectoryMode = "0700";
          StateDirectory = [instance "${instance}-scratch"];
          StateDirectoryMode = "0700";
          ProtectHome = "tmpfs";
          BindReadOnlyPaths = ["${home}:/home/egress"];
          UMask = "0077";
          # Startup and RPC records include signed URLs, stream keys and
          # room tokens. Keep lifecycle events and errors without URLs.
          LogFilterPatterns = "~(request validated|launching chrome|psrpc[.](EgressInternal|IOInfo)[.]).*[uU][rR][lL]";
          LoadCredential = rendered.credentials;
          ExecStartPre = [
            (rendered.render file)
            # Egress leaves one IPC directory per handler and one socket per
            # invocation. Interrupted uploads may still have data beside them.
            "${pkgs.findutils}/bin/find -H /var/lib/${instance}-scratch -xdev -mindepth 1 -maxdepth 2 -type s -delete -o -type d -empty -delete"
          ];
          # The parent withdraws from dispatch and waits for the handlers to
          # finish uploads. A SIGTERM to a handler would cut the recording.
          KillMode = "mixed";
          TimeoutStopSec = lib.mkDefault "infinity";
          Restart = "always";
          RestartSec = "5s";
          LimitNOFILE = 65536;
          RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
          MemoryDenyWriteExecute = false;
          RestrictNamespaces = lib.mkIf settings.enable_chrome_sandbox "user pid net";
          # PulseAudio drops credentials and capabilities even as a dynamic
          # user. Xvfb resets UID and GID before launching xkbcomp. Chromium
          # restricts itself further inside its own user namespace.
          SystemCallFilter =
            config.idr.preset.systemCallFilter
            ++ ["capset" "setresuid" "setresgid" "setuid" "setgid"]
            ++ lib.optionals settings.enable_chrome_sandbox ["chroot" "seccomp"];
        };
      };

      idr.mesh = lib.mkIf config.idr.mesh.enable {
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
        healthChecks.egress = lib.mkIf (health > 0) (lib.mkDefault {http.port = health;});
        healthChecks.livekit-egress-redis = lib.mkDefault {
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
          ${config.idr.mesh.id}.psk = replicas.psk;
        };
      };
    }
  ];
}
