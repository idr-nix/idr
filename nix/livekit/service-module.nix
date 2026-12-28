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
  cfg = config.idr.livekit;
  inherit (cfg) settings replicas;
  inherit (settings) rtc port;
  mesh = config.idr.mesh;
  managed = mesh.enable && cfg.clients != {};
  unit = config.systemd.unitName or name;
  runtime = "idr-livekit-${unit}";
  file = "/run/${runtime}/livekit.json";
  server = lib.getExe' cfg.package "livekit-server";
  inherit
    (top.idr-lib.types.jsonMergedBy {
      description = "list of LiveKit configuration values";
      atomTypes = [top.idr-lib.types.settingsSecret];
      key = _: null;
    })
    json
    ;

  ice = import ./rtc.nix {inherit config lib pkgs;};
  defaults = raw: let
    supplied = top.idr-lib.mapSettingsSecrets lib.id raw;
    monitoring = config.idr.telemetry.collecting && (supplied.prometheus_port or 0) == 0;
  in
    lib.recursiveUpdate ({
        port = 7880;
        # A PSRPC timeout warning includes the request's signed URLs and
        # stream keys. Twirp still records request duration and status.
        logging.component_levels = {
          "psrpc.IngressInternal.StartIngress" = "error";
          "psrpc.EgressInternal.StartEgress" = "error";
        };
        rtc =
          {tcp_port = 7881;}
          // ice.defaults (supplied.rtc or {})
          // lib.optionalAttrs ((supplied.rtc.port_range_start or 0) == 0) {udp_port = 7882;};
      }
      // lib.optionalAttrs monitoring {prometheus.port = 6789;})
    supplied;

  rendered = import ./render-settings.nix {
    inherit top lib pkgs unit settings;
    name = "livekit";
  };
  automaticAddress = ice.automatic rtc;
  finalize = pkgs.writers.writeNu "idr-livekit-settings" (ice.addressScript + builtins.readFile ./settings.nu);
  # 'ports' uses the server's strict configuration parser. Supply an IP
  # when the server would discover one and keep discovery out of the build.
  verified = pkgs.runCommand "livekit-verified" {} ''
    ${server} --config ${rendered.placeholders} --rtc.use_external_ip=false \
      ${lib.optionalString ((rtc.node_ip or "") == "") "--node-ip fd00::1"} ports > "$out"
  '';
  binds = settings.bind_addresses or [""];
  first =
    if binds == []
    then ""
    else lib.head binds;
  host =
    if first == ""
    then "::1"
    else lib.defaultTo first (top.idr-lib.listenerAddress first);
  redis = settings.redis or {};
  sentinel = (redis.sentinel_addresses or []) != [];
  distributed = (redis.address or "") != "" || sentinel || (redis.cluster_addresses or []) != [];
  webhook = settings.webhook or {};
  secretValues =
    [
      (redis.password or null)
      (redis.sentinel_password or null)
      (settings.prometheus.password or null)
    ]
    ++ lib.concatMap (turn: [(turn.secret or null) (turn.credential or null)]) (rtc.turn_servers or []);
  # rtc.udp_port takes either one port or a mux port range written as
  # "start-end". The separate ICE port range takes precedence over a mux.
  mux = rtc.udp_port or 0;
  start = rtc.port_range_start or 0;
  end = rtc.port_range_end or 0;
  forceTCP = rtc.force_tcp or false;
  muxDisabled = mux == 0 || mux == "0";
  range = builtins.match " *([0-9]+) *- *([0-9]+) *" (toString mux);
  udp =
    if start != 0
    then {
      from = start;
      to = end;
    }
    else if range != null
    then {
      from = lib.toIntBase10 (lib.head range);
      to = lib.toIntBase10 (lib.last range);
    }
    else if muxDisabled
    then
      if settings.development or false
      then 7882
      else {
        from = 50000;
        to = 60000;
      }
    else if lib.isInt mux
    then mux
    else lib.toIntBase10 mux;
  api = {
    proto = "tcp";
    inherit port;
  };
  inbound = {
    http = api;
    udp = lib.mkIf (!forceTCP) {
      proto = "udp";
      port = udp;
    };
    stun = lib.mkIf (!forceTCP && start == 0 && (!muxDisabled || settings.development or false) && (rtc.use_stun_port_as_ice or false)) {
      proto = "udp";
      port = 3478;
    };
    tcp = lib.mkIf (rtc.tcp_port != 0) {
      proto = "tcp";
      port = rtc.tcp_port;
    };
  };
  validPort = (types.ints.between 1 65535).check;
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "LiveKit on ${unit} needs a second key ID before replacing an explicit signing secret. Use clients for managed rotation."
      (lib.attrValues (settings.keys or {})))
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.envoy-gateways
    top.self.modules.service.telemetry
    (lib.modules.importApply ./clients.nix top)
    (lib.modules.importApply ./telemetry.nix {inherit top host;})
  ];

  options.idr.livekit = {
    package = mkOption {
      type = types.package;
      default = top.self.packages.${system}.livekit;
      defaultText = lib.literalExpression "inputs.idr.packages.\${system}.livekit";
      description = "The package providing livekit-server.";
    };
    settings = mkOption {
      type = types.submodule {freeformType = types.attrsOf json;};
      default = {};
      apply = defaults;
      description = ''
        LiveKit's native configuration. A secret reference or SOPS source
        supplies the value at runtime, or the path of a credential for
        fields ending in `_file`. Lists concatenate. Set `rtc.node_ip` to
        override this instance's mesh address or its private namespace's
        local IPv6 address.
        The HTTP port defaults to 7880, ICE/TCP to 7881 and the UDP mux
        to 7882 unless an ICE port range is given. With monitoring, the
        Prometheus listener defaults to port 6789.
      '';
    };
    replicas = {
      enable = lib.mkEnableOption "mesh peering and rolling restarts of the members of a distributed LiveKit service";
      psk = mkOption {
        type = types.nullOr top.idr-lib.types.secret;
        default = null;
        description = "WireGuard preshared key shared by replicas of this LiveKit service.";
      };
      count = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        description = "Number of replicas that must accept a managed API key before its clients start signing with it.";
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "LiveKit service ${unit} needs a private namespace. Set idr.mesh.id on a mesh machine or idr.network.join outside the mesh.";
      }
      {
        assertion = mesh.enable || cfg.clients == {};
        message = "Managed idr.livekit.clients on ${unit} require the mesh for key rotation. Outside the mesh, use settings.keys or settings.key_file.";
      }
      {
        assertion = !replicas.enable || (mesh.enable && distributed && replicas.psk != null && !mesh.singleton.enable);
        message = "idr.livekit.replicas on ${unit} needs the mesh, its psk and a shared settings.redis server, Sentinel or cluster, and cannot use a mesh singleton.";
      }
      {
        assertion = !replicas.enable || !managed || replicas.count != null;
        message = "Set idr.livekit.replicas.count on ${unit} for coordinated key rotation.";
      }
      {
        assertion = !sentinel || (redis.sentinel_master_name or "") != "";
        message = "Set idr.livekit.settings.redis.sentinel_master_name on ${unit} to the name Sentinel monitors.";
      }
      {
        assertion = (webhook.urls or []) == [] || (webhook.api_key or "") != "";
        message = "Set idr.livekit.settings.webhook.api_key on ${unit} to the API key ID used to sign events.";
      }
      {
        assertion = managed || (settings.keys or {}) != {} || (settings.key_file or "") != "" || (settings.development or false);
        message = "idr.livekit on ${unit} needs clients, settings.keys or settings.key_file.";
      }
      {
        assertion = !managed || (settings.key_file or "") == "";
        message = "LiveKit on ${unit} would ignore its managed client keys with settings.key_file. Use settings.keys for additional keys.";
      }
      {
        assertion = lib.all isSecret (lib.attrValues (settings.keys or {})) && lib.all (s: isSecret s || s == null || s == "") secretValues;
        message = "idr.livekit.settings on ${unit} takes secret references or SOPS sources for API secrets, passwords and TURN credentials.";
      }
      {
        assertion = binds != [];
        message = "LiveKit on ${unit} needs at least one bind address when setting bind_addresses.";
      }
      {
        assertion = (start != 0 || end == 0) && validPort (udp.from or udp) && validPort (udp.to or udp) && (udp.from or udp) <= (udp.to or udp);
        message = "idr.livekit.settings.rtc on ${unit} needs a UDP port or an increasing range within 1..65535.";
      }
      {
        assertion = validPort port && (rtc.tcp_port == 0 || validPort rtc.tcp_port) && port != rtc.tcp_port;
        message = "idr.livekit.settings.port and rtc.tcp_port on ${unit} need distinct TCP ports. Set rtc.tcp_port to 0 to disable ICE/TCP.";
      }
      {
        assertion = !forceTCP || rtc.tcp_port != 0;
        message = "idr.livekit.settings.rtc.force_tcp on ${unit} requires an ICE/TCP port.";
      }
    ];

    idr.secrets-used = rendered.secrets ++ lib.optional (replicas.psk != null) replicas.psk;
    idr.secrets-restarts = rendered.restartTargets;
    process.argv = [server "--config" file];
    systemd.service = {
      description = "LiveKit media server ${unit}";
      restartTriggers = lib.optional (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) verified;
      serviceConfig = {
        DynamicUser = true;
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0700";
        UMask = "0077";
        # The shared API logger includes the source or custom template
        # URL. Keep diagnostics for other calls and default templates.
        LogFilterPatterns = ''~API Egress[.]Start(Web|RoomComposite)Egress.*"(url|baseUrl)":[[:space:]]*"[^"]'';
        LoadCredential =
          rendered.credentials
          ++ lib.optional managed "livekit-keys:${config.idr.secrets.livekit-keys.path}";
        ExecStartPre =
          [
            (rendered.render file)
          ]
          ++ lib.optional (automaticAddress || managed) (lib.escapeShellArgs (
            [finalize file]
            ++ lib.optional automaticAddress "--address"
            ++ lib.optional managed "--clients"
          ));
        TimeoutStopSec = lib.mkDefault "infinity";
        Restart = "always";
        RestartSec = "5s";
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
      };
    };
    idr.network.restartOnAddressChange = lib.mkDefault (mesh.enable && automaticAddress);
    idr.mesh = lib.mkIf mesh.enable {
      healthChecks.livekit.http = {
        inherit host port;
        path = "/";
      };
      startupCheck = lib.mkDefault [
        (lib.getExe pkgs.curl)
        "--silent"
        "--fail"
        "--noproxy"
        "*"
        "--max-time"
        "2"
        "http://${top.idr-lib.normalizeHost host}:${toString port}/"
      ];
      rolling = lib.mkIf replicas.enable {
        enable = lib.mkDefault true;
        wait = lib.mkDefault 10;
      };
      peers = lib.mkMerge (
        lib.mapAttrsToList (_: client: {
          ${client.meshId} = {
            inherit (client) psk;
            inherit inbound;
          };
        })
        cfg.clients
        ++ lib.optional replicas.enable {
          ${mesh.id} = {
            inherit (replicas) psk;
            inbound.http = lib.mkIf managed api;
          };
        }
      );
    };
  };
}
