top: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) meshRange uplinkRoutes;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.time;
  mesh = config.idr.mesh or {};
  inMesh = mesh.enable or false;
  unit = config.systemd.unitName;
  label = "idr-time-${unit}";
  user = "idr-time-${builtins.substring 0 16 (builtins.hashString "sha256" unit)}";
  runtime = "/run/${label}";
  state = "/var/lib/${label}";
  owner = cfg.setClock;
  serving = cfg.clients != {};
  clients = lib.attrValues cfg.clients;
  access = client:
    meshRange {
      ipv6Prefix = mesh.ipv6Prefix;
      id = client.meshId;
    };
  collecting = config.idr.telemetry.collecting;
  servers = import ./servers.nix {inherit lib top cfg;};
  network = cfg.uplink || cfg.servers != [] || inMesh;
  control = cfg.uplink || cfg.meshServers != {} || collecting;
  fallback = cfg.uplink && (cfg.meshServers != {} || cfg.servers != [] || cfg.hostClock);
  # Chrony cannot limit steps to one source. With others beside the host's
  # clock, each change to one that disagrees would make the clock jump.
  followsHost = owner && cfg.hostClock && !cfg.uplink && cfg.servers == [] && cfg.meshServers == {};
  # chronyd rejects a refclock whose samples are far apart, as after a step of
  # the host's clock. Drop filtered samples that mix the old and the new time,
  # and keep few of the old ones, or the guest follows only after minutes.
  refclockOptions = lib.optionalString followsHost " maxsamples 8 maxdispersion 1";
  # Chrony cannot see WireGuard authentication. Its default mix mode would
  # require an NTS source even when only a mesh gateway can answer. Set
  # trust explicitly for both and leave require off.
  settings = ''
    pidfile ${runtime}/pid
    bindcmdaddress ${runtime}/control
    cmdport 0
    port ${
      if serving
      then toString cfg.port
      else "0"
    }
    driftfile ${state}/drift
    ntsdumpdir ${state}
    authselectmode ignore
    ${lib.optionalString owner ''
      makestep 0.1 ${
        if followsHost
        then "-1"
        else "1"
      }
      rtcsync
    ''}
    ${lib.optionalString cfg.hostClock "refclock PHC /dev/ptp_virtio poll 2 dpoll -2 optional${refclockOptions}"}
    ${lib.optionalString (serving && (mesh.ipv6Prefix or null) != null) (lib.concatMapStringsSep "\n" (c: "allow ${access c}") clients)}
    sourcedir ${dirOf config.configData."configured.sources".path}
    ${lib.optionalString control "sourcedir ${runtime}"}
    ${cfg.extraConfig}
  '';
  chronyd = lib.getExe' cfg.package "chronyd";
  chronyc = lib.getExe' cfg.package "chronyc";
  checked = name: text:
    pkgs.writeTextFile {
      inherit name text;
      checkPhase = lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''
        ${chronyd} -p -f "$target" > /dev/null
      '';
    };
  configuration = checked "chrony.conf" settings;
  fixed = checked "configured.sources" servers.sources;
  socket = "${runtime}/control";
  client = {
    User = user;
    ReadWritePaths = [runtime];
    RestrictAddressFamilies = ["AF_UNIX"];
  };
  supervisor = pkgs.callPackage ./sources {};
  parameters = pkgs.writeText "idr-time-sources.json" (builtins.toJSON {
    version = 1;
    inherit runtime chronyc collecting;
    inherit (cfg) meshServers uplink hostClock;
    fallbackDelaySeconds =
      if fallback
      then cfg.fallbackDelaySeconds
      else null;
    inherit (servers) names;
  });
  meshId = types.strMatching "[0-9a-f]{12}";
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [top.self.modules.service.preset top.self.modules.service.telemetry];

  options.idr.time = {
    package = lib.mkPackageOption pkgs "chrony" {};
    managed = mkOption {
      internal = true;
      type = types.bool;
      default = false;
      description = "Whether the machine coordinates clock setters.";
    };
    setClock = mkOption {
      type = types.bool;
      default = true;
      description = "Adjust the machine's clock. At most one service can do so. A service with this off runs chronyd -x and can still serve clients.";
    };
    hostClock = mkOption {
      type = types.bool;
      default = false;
      defaultText = lib.literalMD "true in an IDR MicroVM guest, false elsewhere";
      description = "Take time from the MicroVM host's virtio clock without a network connection.";
    };
    uplink = mkOption {
      type = types.bool;
      default = !cfg.hostClock;
      defaultText = lib.literalMD "true unless hostClock is enabled";
      description = "Use the uplinks' NTP server names and addresses, including those accepted from DHCP, when higher-priority sources are unavailable. Disable to send them no requests.";
    };
    fallbackDelaySeconds = mkOption {
      type = types.ints.unsigned;
      default = 60;
      description = "Seconds to wait after Chrony reports all higher-priority sources unavailable before using the uplink. With only the uplink configured, there is no delay.";
    };
    servers = mkOption {
      type = types.listOf types.singleLineStr;
      default = [];
      example = ["10.20.0.10" "time.cloudflare.com nts"];
      description = "Arguments to Chrony's server directive, one server per entry. The service supplies iburst and maxunreach 0, trust for authenticated sources and maxntsretry 10 for NTS.";
    };
    extraConfig = mkOption {
      type = types.lines;
      default = "";
      description = "Additional chrony.conf directives, for example minsources or maxdistance.";
    };
    port = mkOption {
      type = types.port;
      default = 123;
      description = "UDP port for the declared mesh clients. Without clients the service listens on no NTP port.";
    };
    meshServers = mkOption {
      default = {};
      type = types.attrsOf (types.submodule {
        options.port = mkOption {
          type = types.port;
          default = 123;
          description = "NTP port of this mesh peer.";
        };
      });
      description = "Trusted time sources, keyed by mesh peer ID. The client's module sets this from the gateway. Ready instances take precedence over physical servers.";
    };
    clients = mkOption {
      default = {};
      description = "Mesh services allowed to query this time server.";
      type = types.attrsOf (types.submodule (client: {
        options = {
          meshId = mkOption {
            type = meshId;
            description = "Mesh ID shared by the client's instances.";
          };
          psk = mkOption {
            type = top.idr-lib.types.secret;
            description = "WireGuard preshared key between this service and the client. Give a source that both machines can read to use the client module.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = "Import alongside the time service on a client to peer with this gateway and follow its ready instances.";
          };
        };
        config.module = {
          imports = [mesh.peers.${client.config.meshId}.module];
          idr.time.meshServers.${mesh.id}.port = cfg.port;
        };
      }));
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = cfg.managed;
          message = "The time service ${unit} needs the time module on the machine.";
        }
        {
          assertion = !serving || (inMesh && lib.all (client: client.meshId != mesh.id) clients);
          message = "Time service ${unit} needs a mesh ID distinct from its clients' IDs to serve time.";
        }
        {
          assertion = lib.all (id: inMesh && id != mesh.id && mesh.peers ? ${id}) (lib.attrNames cfg.meshServers);
          message = "Each idr.time.meshServers entry on ${unit} must name another service declared in idr.mesh.peers.";
        }
        {
          assertion = lib.allUnique servers.names;
          message = "Time service ${unit} declares a server more than once.";
        }
      ];
      idr.stateDirectories.default = "/var/lib/private/${label}";
      configData."configured.sources".source = fixed;
      process.argv = [
        chronyd
        "-U"
        "-u"
        user
        "-d"
        "-f"
        configuration
        (
          if owner
          then "-s"
          else "-x"
        )
      ];
      systemd.service = {
        description = "Chrony time service ${unit}";
        before = lib.optional owner "time-sync.target";
        wants = lib.optional owner "time-sync.target" ++ lib.optional control "${unit}-sources.service";
        # Reloading the source directories retains the measurements of
        # unchanged servers. The main configuration needs a restart.
        reloadTriggers = [fixed];
        environment.LD_LIBRARY_PATH = lib.mkIf (!network) "${systemdPackage}/lib";
        serviceConfig = {
          Type = "notify";
          User = user;
          RuntimeDirectory = label;
          RuntimeDirectoryMode = "0700";
          StateDirectory = label;
          StateDirectoryMode = "0700";
          ExecReload = ["${chronyc} -h ${socket} reload sources"];
          AmbientCapabilities = lib.optional owner "CAP_SYS_TIME" ++ lib.optional (serving && cfg.port < 1024) "CAP_NET_BIND_SERVICE";
          ProtectClock = !owner;
          SystemCallFilter = config.idr.preset.systemCallFilter ++ lib.optional owner "@clock";
          PrivateNetwork = lib.mkIf (!network) true;
          PrivateDevices = !cfg.hostClock;
          DeviceAllow = lib.optional cfg.hostClock "char-ptp rw";
        };
      };
      systemd.services = lib.optionalAttrs control {
        sources = {
          description = "Follow the time sources of ${unit}";
          wants = lib.optional cfg.uplink "idr-time-uplink.service";
          after = ["${unit}.service"] ++ lib.optional cfg.uplink "idr-time-uplink.service";
          partOf = ["${unit}.service"];
          requisite = ["${unit}.service"];
          serviceConfig =
            client
            // {
              Type = "exec";
              # systemd keeps a preserved DynamicUser directory under /run/private.
              BindReadOnlyPaths = lib.optional cfg.uplink ["/run/idr-ntp-links:/run/idr-ntp-uplink"];
              ExecStart = "${lib.getExe supervisor} ${parameters}";
              Restart = "on-failure";
              RestartSec = 5;
            };
        };
      };
      idr.telemetry = import ./telemetry.nix {inherit lib unit runtime fallback;};
    }
    (lib.mkIf owner {
      # chronyd signals readiness before its first measurement. Give units
      # ordered after time-sync.target a bounded wait for the initial step.
      systemd.services.sync = {
        description = "Wait for the first clock correction by ${unit}";
        wantedBy = ["time-sync.target"];
        before = ["time-sync.target"];
        after = ["${unit}.service"];
        unitConfig.ConditionPathIsSocket = socket;
        serviceConfig =
          client
          // {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "-${chronyc} -h ${socket} waitsync 30 0.05 0 1";
            StandardOutput = "null";
          };
      };
    })
    (lib.mkIf (!owner) {
      # A server running with -x assumes a free-running clock. A step by
      # the host invalidates its estimate even if Chrony misses the step.
      systemd.timers.resample = {
        wantedBy = ["${unit}.service"];
        partOf = ["${unit}.service"];
        timerConfig.OnClockChange = true;
      };
      systemd.services.resample = {
        description = "Refresh ${unit}'s measurements after a clock step";
        after = ["${unit}.service"];
        unitConfig.ConditionPathIsSocket = socket;
        serviceConfig =
          client
          // {
            Type = "oneshot";
            ExecStart = ''${chronyc} -h ${socket} -m "reset sources" "burst 4/8"'';
          };
      };
    })
    (lib.optionalAttrs (options ? idr.mesh.peers) {
      idr.mesh = {
        peers = lib.mkMerge (map (c: {
            ${c.meshId} = {
              inherit (c) psk;
              inbound.ntp = {
                proto = "udp";
                inherit (cfg) port;
              };
            };
          })
          clients);
        units = lib.optional (control && cfg.meshServers != {}) "sources";
      };
    })
    (lib.optionalAttrs (options ? idr.secrets-used) {
      idr.secrets-used = map (c: c.psk) clients;
    })
    (lib.mkIf network {
      idr.network = {
        join = lib.mkIf (!inMesh) (lib.mkDefault unit);
        dns.upstream = lib.mkIf servers.dns (lib.mkDefault "physical");
        links.physical.routes = uplinkRoutes servers.routes;
      };
    })
  ];
}
