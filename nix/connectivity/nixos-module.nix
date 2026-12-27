top: {
  config,
  lib,
  pkgs,
  options,
  utils,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.connectivity;
  physical = config.idr.network.physical.units;
  transport6 = "${cfg.ipv6Prefix}::/48";
  lanType = import ./lan/endpoint-type.nix {inherit lib top;};
  source = types.nullOr top.idr-lib.types.secretSource;
  server = cfg.server;
  password = name:
    mkOption {
      type = source;
      default = null;
      description = "Source of the ${name} password on this machine.";
    };
  port = default: description:
    mkOption {
      inherit default description;
      type = types.port;
    };
  serverType = types.submodule {
    options = {
      domain = mkOption {
        type = types.nonEmptyStr;
        description = "DNS name on the certificate of your rendezvous and relay server.";
      };
      group = mkOption {
        type = types.nonEmptyStr;
        description = "Client group on that server. Instances can share a group.";
      };
      natsPassword = password "NATS rendezvous";
      turnPassword = password "TURN relay";
      port = port 3478 "UDP listener for STUN and TURN.";
      tlsPort = port 5349 "DTLS and TLS listener for STUN and TURN.";
      natsPort = port 4222 "Rendezvous listener for Core NATS with TLS.";
      caFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = "PEM certificate authority for this server. Null uses the system roots.";
      };
      retainFor = mkOption {
        type = types.ints.unsigned;
        default = 86400;
        description = "Seconds to retain the old server credentials on this machine.";
      };
    };
  };
  groups = client:
    types.attrsOf (types.submodule ({config, ...}: {
      options =
        {
          psk = mkOption {
            type = top.idr-lib.types.secret;
            description = "Shared secret authenticating the group's machine introductions.";
          };
          previousPsk = mkOption {
            type = types.nullOr top.idr-lib.types.secret;
            default =
              if (config.psk.source.rotationKey or null) != null
              then {
                previousOf = config.psk;
                retainFor = 172800;
              }
              else null;
            defaultText = "The previous PSK for 48 hours for a generated key, null otherwise.";
            description = "The retained introduction secret, when the publisher allows an overlap during rotation.";
          };
          ports = mkOption {
            type = types.listOf types.port;
            default = [];
            description = "UDP ports of the advertised service.";
          };
          setupPorts = mkOption {
            type = types.listOf types.port;
            default = [];
            description = "Additional UDP ports for setup. A reply on a setup port alone does not prove that service traffic is getting through.";
          };
        }
        // lib.optionalAttrs client {
          addresses = mkOption {
            type = types.listOf types.nonEmptyStr;
            default = [];
            description = "Direct IPv4 and IPv6 addresses of the remote machine.";
          };
          lan = mkOption {
            type = types.nullOr lanType;
            default = null;
            description = "Optional signed LAN discovery endpoint on the remote machine.";
          };
          port = port 61009 "Connectivity listener of the remote machine.";
        };
    }));
  slots = lib.filter (n: server != null && server."${n}Password" != null) ["nats" "turn"];
  credential = n: "idr-connectivity-${n}";
  current = n: config.idr.secrets.${credential n};
  previous = n: config.idr.secrets."${credential n}-previous";
  grants = lib.concatMap (c: [c.psk] ++ lib.optional (c.previousPsk != null) c.previousPsk) (lib.attrValues (cfg.publish // cfg.peers));
  secrets = lib.concatMap (n: [(current n) (previous n)]) slots ++ grants;
  reloads = lib.unique (map (s: s.reloadTarget) grants);
  targets = lib.unique (map (s: s.restartTarget) secrets);
  hostEntries = lib.filterAttrs (_: c: c.lan != null) cfg.peers;
  lan = hostEntries != {} || cfg.lan.peers != {};
  mesh = config.idr.mesh.enable or false;
  network = config.idr.network.enable;
  package = pkgs.callPackage ./. {};
  tool = lib.getExe package;
  path = s: toString s.path;
  group = c: {
    psk = path c.psk;
    previous = lib.mapNullable path c.previousPsk;
    inherit (c) ports setupPorts;
  };
  range = p:
    if lib.isInt p
    then {
      from = p;
      to = p;
    }
    else p;
  ranges = lib.unique (map range (cfg.allowedPorts ++ lib.concatMap (p: p.ports ++ p.setupPorts) (lib.attrValues cfg.publish)));
  settings = pkgs.writeText "idr-connectivity.json" (builtins.toJSON {
    inherit (cfg) listenPort publicAddresses maxPeers ipv4Prefix ipv6Prefix;
    inherit network mesh;
    allowedPorts = ranges;
    publish = lib.mapAttrs (_: group) cfg.publish;
    peers = lib.mapAttrs (n: c:
      group c
      // {
        inherit (c) addresses port;
        lan =
          if c.lan != null
          then n
          else null;
      })
    cfg.peers;
    server =
      if server == null
      then null
      else {
        inherit (server) domain group caFile port tlsPort natsPort;
        credentials = lib.genAttrs slots (n: [(path (current n)) (path (previous n))]);
      };
  });
  portText = p:
    if p.from == p.to
    then toString p.from
    else "${toString p.from}-${toString p.to}";
  onTunnel =
    lib.concatMapStringsSep "\n" (p: ''
      iifname "idr-connect" udp dport ${portText p} accept
      ct status dnat ip daddr ${cfg.ipv4Prefix}.0.1 udp dport ${portText p} accept
      ct status dnat ip6 daddr ${transport6} udp dport ${portText p} accept
    '')
    ranges;
  openPort = "udp dport ${toString cfg.listenPort} accept";
  ports = [
    {
      proto = "udp";
      port = cfg.listenPort;
    }
  ];
  mapping = cfg.portMapping.enable;
  validAddress = addr: let
    inherit (top.idr-lib.ip) contains isUnicast;
  in
    isUnicast addr
    && !(lib.any (network: contains network addr) [
      "${cfg.ipv4Prefix}.0.0/16"
      transport6
      "240.0.0.0/4"
      "::/3"
      "fec0::/10"
    ]);
  portFirewall = import ./portmap/firewall.nix;
  run = "idr-connectivity";
  directory = "/run/${run}";
  variables = {
    DeviceAllow = ["/dev/net/tun rw"];
    PrivateDevices = false;
  };
  rule = physical.uplinkRules "iif" openPort;
in {
  key = toString ./nixos-module.nix;
  imports =
    [top.self.modules.nixos.network top.self.modules.nixos.secrets]
    ++ top.idr-lib.importApplyAll top [./lan/nixos-module.nix ./telemetry.nix];

  options.idr.connectivity = {
    enable = lib.mkEnableOption "machine connectivity and stable UDP addresses";
    server = mkOption {
      type = types.nullOr serverType;
      default = null;
      description = "One self-hosted server's client endpoint. With null, use only direct discovery and configured paths.";
    };
    portMapping.enable = lib.mkEnableOption "automatic PCP, NAT-PMP and UPnP mappings for the shared UDP port";
    listenPort = port 61009 "UDP port reserved for authenticated checks and shared datagrams.";
    publicAddresses = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      description = "Advertised direct addresses in addition to local candidates. These must be numeric IP literals.";
    };
    ipv4Prefix = mkOption {
      type = types.strMatching ''([0-9]{1,3})\.([0-9]{1,3})'';
      default = "10.250";
      description = "First two octets of a private IPv4 /16 reserved for transport addresses in the uplink namespace.";
    };
    ipv6Prefix = mkOption {
      type = top.idr-lib.types.ulaPrefix;
      default = "fd88:2ace:31fb";
      example = "fd72:069c:42ae";
      description = "IPv6 ULA /48 reserved for transport addresses in the uplink namespace, as three full lowercase groups. Use the same prefix on machines that need the same address for each peer.";
    };
    maxPeers = mkOption {
      type = types.ints.between 1 65533;
      default = 8192;
      description = "Upper bound on distinct remote machines maintained at once.";
    };
    publish = mkOption {
      type = groups false;
      default = {};
      description = "Groups allowed to introduce themselves, keyed by the common service and group identifier.";
    };
    peers = mkOption {
      type = groups true;
      default = {};
      description = "Introductions to initiate before a peer inventory exists. Service modules supply these from their exported endpoints.";
    };
    allowedPorts = mkOption {
      type = types.listOf top.idr-lib.types.portOrRange;
      default = [];
      description = "Local UDP ports allowed through the shared transport. Services add their listeners here.";
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      assertions = [
        {
          assertion = lib.all (n: builtins.match "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?" n != null) (lib.attrNames (cfg.peers // cfg.publish));
          message = "idr.connectivity: group identifiers must be lowercase DNS labels.";
        }
        {
          assertion = lib.intersectAttrs cfg.peers cfg.publish == {};
          message = "idr.connectivity: do not publish and initiate the same introduction on one machine.";
        }
        {
          assertion = lib.all validAddress (cfg.publicAddresses ++ lib.concatMap (p: p.addresses) (lib.attrValues cfg.peers));
          message = "idr.connectivity: publicAddresses and peer addresses must be unicast IP literals outside the transport prefixes.";
        }
        {
          assertion = lib.all (p: p.addresses != [] || p.lan != null || (server != null && server.natsPassword != null)) (lib.attrValues cfg.peers);
          message = "idr.connectivity: to find a peer at startup, provide addresses, its signed LAN endpoint or a server with rendezvous credentials.";
        }
        {
          assertion = let
            parts = map lib.toInt (lib.splitString "." cfg.ipv4Prefix);
            a = lib.head parts;
            b = lib.last parts;
          in
            b <= 255 && (a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168));
          message = "idr.connectivity.ipv4Prefix must name a private /16.";
        }
        {
          assertion = lib.all (p: p.from <= p.to && (p.to < cfg.listenPort || p.from > cfg.listenPort)) ranges;
          message = "idr.connectivity: consumer ports must exclude the shared UDP listener and ranges must be ordered.";
        }
        {
          assertion =
            physical.enabled
            || config.networking.nftables.enable
            || (!mapping && (cfg.publish == {} || !config.networking.firewall.enable));
          message = "idr.connectivity: set networking.nftables.enable for port mapping or direct access to published ports through the root firewall.";
        }
      ];
      idr.connectivity.lan.peers = lib.mapAttrs (_: p: removeAttrs p.lan ["id"]) hostEntries;
      idr.secrets = lib.concatMapAttrs (n: _: {
        "${credential n}" = server."${n}Password";
        "${credential n}-previous" = {
          previousOf = current n;
          inherit (server) retainFor;
        };
      }) (lib.genAttrs slots (_: true));
      idr.secrets-used = secrets;
      boot.kernelModules = ["tun" "nf_conntrack"];
      idr.network.reservedPorts = ports;
      networking.firewall = lib.mkIf (!physical.enabled) {
        allowedUDPPorts = [cfg.listenPort];
        extraInputRules = lib.mkIf config.networking.nftables.enable onTunnel;
        interfaces.idr-connect = {
          allowedUDPPorts = lib.concatMap (p: lib.optional (p.from == p.to) p.from) ranges;
          allowedUDPPortRanges = lib.filter (p: p.from != p.to) ranges;
        };
      };
      idr.network.physical.extraInputRules = lib.mkIf physical.enabled (lib.mkAfter (lib.concatStringsSep "\n" [rule onTunnel]));
      systemd.services.idr-connectivity-links = physical.service {
        description = "Keep the transport device and kernel translations across restarts";
        wantedBy = ["multi-user.target"];
        restartIfChanged = false;
        serviceConfig = top.idr-lib.hardening.network (variables
          // {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = lib.getExe' pkgs.coreutils "true";
            ExecStop = "${tool} retire";
            AmbientCapabilities = ["CAP_NET_ADMIN"];
          });
      };
      systemd.services.idr-connectivity = physical.client {
        description = "Discover machine paths and forward declared UDP ports";
        # Successive firewall audits can run on different OS threads.
        # Each glibc arena can retain the space of a full nftables dump.
        environment.MALLOC_ARENA_MAX = lib.mkDefault "2";
        wantedBy = ["multi-user.target"];
        stopIfChanged = false;
        wants = targets ++ reloads ++ ["network.target"] ++ lib.optional lan "idr-connectivity-lan.service";
        requires = ["idr-connectivity-links.service"];
        after = targets ++ reloads ++ ["network.target" "idr-connectivity-links.service"] ++ lib.optional lan "idr-connectivity-lan.service";
        unitConfig.ReloadPropagatedFrom = reloads;
        unitConfig.StartLimitIntervalSec = 0;
        serviceConfig = top.idr-lib.hardening.network (variables
          // {
            Type = "exec";
            ExecStart = utils.escapeSystemdExecArgs [tool "run" settings];
            ExecReload = "${lib.getExe' pkgs.coreutils "kill"} -HUP $MAINPID";
            AmbientCapabilities = ["CAP_NET_ADMIN"] ++ lib.optional (cfg.listenPort < 1024) "CAP_NET_BIND_SERVICE";
            Restart = "always";
            RestartSec = "2s";
            RuntimeDirectory = run;
            RuntimeDirectoryMode = "0755";
            StateDirectory = run;
            StateDirectoryMode = "0700";
            SupplementaryGroups = lib.unique (map (s: s.group) secrets ++ lib.optional mesh "idr-mesh-transport");
            # The discovery service retains its directory across restarts.
            # Its original path traverses /run/private, accessible only to root.
            BindReadOnlyPaths = lib.optional lan "-/run/idr-connectivity-lan:/run/idr-connectivity-verified";
          });
      };
      environment.etc."idr-connectivity/config.json".source = settings;
      environment.systemPackages = [package];
    }
    (lib.mkIf mapping {
      systemd.services.idr-connectivity-mapping = physical.client {
        description = "Map the shared UDP socket on the local gateway";
        wantedBy = ["multi-user.target"];
        after = ["idr-connectivity.service" "network-online.target"];
        wants = ["network-online.target"];
        serviceConfig = top.idr-lib.hardening.network {
          ExecStart = utils.escapeSystemdExecArgs [(lib.getExe (pkgs.callPackage ./portmap {})) (toString cfg.listenPort) "/run/idr-connectivity-mapping/mapping.json"];
          RuntimeDirectory = "idr-connectivity-mapping";
          RuntimeDirectoryMode = "0755";
          Restart = "always";
          RestartSec = "15s";
        };
      };
      idr.network.physical = lib.mkIf physical.enabled {
        tables.idr_physical = portFirewall.declarations;
        extraInputRules = portFirewall.inputRules;
      };
      networking.nftables.tables.nixos-fw.content = lib.mkIf (!physical.enabled) portFirewall.declarations;
      networking.firewall.extraInputRules = lib.mkIf (!physical.enabled) portFirewall.inputRules;
    })
    (lib.optionalAttrs (options.environment ? persistence) {
      environment.persistence = lib.mkIf (config.idr.preset.impermanence.enable or false) {
        ${config.idr.preset.impermanence.persistDir or "/persist"}.directories = [
          {
            directory = "/var/lib/private/idr-connectivity";
            user = "root";
            group = "root";
            mode = "0700";
          }
        ];
      };
    })
  ]);
}
