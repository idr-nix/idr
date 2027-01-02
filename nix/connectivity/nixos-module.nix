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
  # The /48 of local VMs, zeros for the workspace ID, a machine ID.
  workspaceAddressType = types.nullOr (types.strMatching "([0-9a-f]{1,4}:){3}0:0(:[0-9a-f]{1,4}){3}");
  vmNetwork = config.idr.qemu.networkPrefix or null;
  machineId = config.idr.preset.base.id or null;
  source = types.nullOr top.idr-lib.types.secretSource;
  defaults =
    if cfg.server == null
    then {}
    else import ./endpoints.nix lib cfg.server;
  password = name:
    mkOption {
      type = source;
      default = null;
      description = "Source of the ${name} password on this machine.";
    };
  portType = types.ints.between 1 65535;
  port = default: description:
    mkOption {
      inherit default description;
      type = portType;
    };
  host = {
    domain = mkOption {
      type = types.nonEmptyStr;
      description = "Host to contact. For TLS or DTLS, use the DNS name on the certificate.";
    };
    caFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "PEM certificate authority for this server. Null uses the system roots.";
    };
  };
  access = {
    group = mkOption {
      type = types.nonEmptyStr;
      description = "Client group on that server. Instances can share a group.";
    };
    retainFor = mkOption {
      type = types.ints.unsigned;
      default = 86400;
      description = "Seconds to retain the old server credentials on this machine.";
    };
  };
  datagram = {
    port = port 3478 "UDP listener for STUN and TURN.";
    tlsPort = port 5349 "DTLS and TLS listener for STUN and TURN.";
  };
  rendezvous = port 4222 "Rendezvous listener for Core NATS with TLS.";
  serverType = types.submodule {
    options =
      host
      // access
      // datagram
      // {
        natsPassword = password "NATS rendezvous";
        turnPassword = password "TURN relay";
        natsPort = rendezvous;
      };
  };
  authenticated =
    access
    // {
      password = mkOption {
        type = top.idr-lib.types.secretSource;
        description = "Source of the password, provided separately on each machine.";
      };
    };
  named = description: default: options:
    mkOption {
      type = types.attrsOf (types.submodule {
        options =
          options
          // {
            enable = mkOption {
              type = types.bool;
              default = true;
              description = "Use this endpoint on this machine.";
            };
            priority = mkOption {
              type = types.int;
              default = 100;
              description = "Try lower numbers first, then names in alphabetical order. A working endpoint stays in use until it fails.";
            };
          };
      });
      inherit description default;
    };
  endpoints = description: options: named description {} (host // options);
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
        // lib.optionalAttrs (!client) {
          dhtClients = mkOption {
            type = types.attrsOf types.bool;
            default = {default = true;};
            description = "Client names to look up when DHT discovery is enabled. Each installation sharing a group needs its own name. An empty set excludes this group.";
          };
        }
        // lib.optionalAttrs client {
          dhtClient = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = "default";
            description = "Name of this installation in the publisher's `dhtClients`. Null excludes this peer from DHT discovery.";
          };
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
          workspaceAddress = mkOption {
            type = workspaceAddressType;
            default = null;
            description = "The remote machine's `idr.connectivity.workspaceAddress`. Only as a local or lab VM this machine looks for the peer there, with its own workspace ID in place of the zeros.";
          };
          port = port 61009 "Connectivity listener of the remote machine.";
          optional = mkOption {
            type = types.bool;
            default = false;
            description = "Whether the consumer also reaches the remote machine in a way of its own. Such a peer needs no way to find it at startup.";
          };
        };
    }));
  enabled = lib.filterAttrs (_: endpoint: endpoint.enable);
  stun = enabled cfg.stun;
  turn = enabled cfg.turn;
  nats = enabled cfg.nats;
  bootstrap = enabled cfg.dht.bootstrap;
  dhtClients = lib.mapAttrs (_: c: lib.attrNames (lib.filterAttrs (_: use: use) c.dhtClients)) cfg.publish;
  # Keep the previous passwords of the single-server configuration in place.
  credential = kind: name: "idr-connectivity-${kind}" + lib.optionalString (name != "default") "-${top.idr-lib.shortHash 16 name}";
  slots = kind: lib.mapAttrs' (name: lib.nameValuePair (credential kind name));
  passwords = slots "turn" turn // slots "nats" nats;
  current = n: config.idr.secrets.${n};
  previous = n: config.idr.secrets."${n}-previous";
  grants = lib.concatMap (c: [c.psk] ++ lib.optional (c.previousPsk != null) c.previousPsk) (lib.attrValues (cfg.publish // cfg.peers));
  secrets = lib.concatMap (n: [(current n) (previous n)]) (lib.attrNames passwords) ++ grants;
  reloads = lib.unique (map (s: s.reloadTarget) grants);
  targets = lib.unique (map (s: s.restartTarget) secrets);
  hostEntries = lib.filterAttrs (_: c: c.lan != null) cfg.peers;
  lan = hostEntries != {} || cfg.lan.peers != {};
  mesh = config.idr.mesh.enable or false;
  network = config.idr.network.enable;
  package = pkgs.callPackage ./. {};
  tool = lib.getExe package;
  path = s: toString s.path;
  ordered = render: entries:
    map (name: {inherit name;} // render name entries.${name})
    (lib.sort (a: b: entries.${a}.priority < entries.${b}.priority) (lib.attrNames entries));
  client = kind:
    ordered (name: endpoint: let
      n = credential kind name;
    in
      {
        inherit (endpoint) domain caFile port;
        password = path (current n);
        previous = path (previous n);
      }
      // (
        if kind == "turn"
        then {
          inherit (endpoint) tlsPort realm priority;
          usernames =
            if endpoint.group != null
            then map (suffix: "${endpoint.group}-${suffix}") ["a" "b"]
            else [endpoint.username];
        }
        else {inherit (endpoint) group;}
      ));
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
        workspace = c.workspaceAddress;
        lan =
          if c.lan != null
          then n
          else null;
      })
    cfg.peers;
    stun = ordered (_: endpoint: {inherit (endpoint) domain port tlsPort caFile;}) stun;
    turn = client "turn" turn;
    nats = client "nats" nats;
    dht =
      if cfg.dht.enable
      then {
        bootstrap = ordered (_: node: {inherit (node) domain port;}) bootstrap;
        listeners = lib.filterAttrs (_: names: names != []) dhtClients;
        callers = lib.mapAttrs (_: c: c.dhtClient) (lib.filterAttrs (_: c: c.dhtClient != null) cfg.peers);
      }
      else null;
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
      description = "Shorthand for the `default` STUN endpoint and, with their passwords, TURN and NATS endpoints.";
    };
    stun = endpoints "Named STUN servers for discovering the public address of the shared UDP socket." {
      inherit (datagram) port;
      tlsPort = mkOption {
        type = types.nullOr portType;
        default = null;
        description = "DTLS port to try if plain STUN fails. Null uses UDP alone.";
      };
    };
    turn = endpoints "Named TURN servers for relaying traffic when direct paths fail." (authenticated
      // datagram
      // {
        group =
          access.group
          // {
            type = types.nullOr types.nonEmptyStr;
            default = null;
          };
        username = mkOption {
          type = types.nullOr types.nonEmptyStr;
          default = null;
          description = "Exact TURN username for a server that does not use IDR client groups.";
        };
        realm = mkOption {
          type = types.nullOr types.nonEmptyStr;
          default = null;
          description = "Expected TURN authentication realm. Null uses the server's domain.";
        };
      });
    nats = endpoints "Named Core NATS servers for exchanging machine addresses." (authenticated // {port = rendezvous;});
    dht = {
      enable = lib.mkEnableOption "encrypted peer introductions through the BitTorrent Mainline DHT";
      bootstrap =
        named "Starting nodes for the Mainline DHT. Setting these replaces the public default." {
          libtorrent = {
            domain = "dht.libtorrent.org";
            port = 25401;
          };
        } {
          inherit (host) domain;
          port = port 6881 "UDP port of this DHT node.";
        };
    };
    portMapping.enable = lib.mkEnableOption "automatic PCP, NAT-PMP and UPnP mappings for the shared UDP port";
    listenPort = port 61009 "UDP port reserved for authenticated checks and shared datagrams.";
    publicAddresses = mkOption {
      type = types.listOf top.idr-lib.types.ipAddress;
      default = [];
      description = "Advertised direct addresses in addition to local candidates. These must be numeric IP literals.";
    };
    workspaceAddress = mkOption {
      type = workspaceAddressType;
      default =
        if (cfg.lan.advertise && cfg.lan.interfaces == []) || vmNetwork == null || machineId == null
        then null
        else "${vmNetwork}:0:0:${lib.concatStringsSep ":" (lib.genList (i: builtins.substring (4 * i) 4 machineId) 3)}";
      defaultText = lib.literalMD "the address of this machine's local VM, with zeros for the workspace ID; null with `lan.advertise` on all uplinks";
      example = "fd3e:aacc:e60e:0:0:1e6f:6e96:b47c";
      description = "Where the machines that run beside this one as local or lab VMs look for it, with their own workspace ID in place of the zeros. Service modules export it with their endpoints. Null leaves them the other ways of finding this machine.";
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
      idr.connectivity = lib.genAttrs ["stun" "turn" "nats"] (kind: {
        default = lib.mkIf (defaults ? ${kind}) (lib.mapAttrs (_: lib.mkDefault) (defaults.${kind} or {}));
      });
    }
    {
      assertions = [
        {
          assertion = lib.all (s: (s.group == null) != (s.username == null)) (lib.attrValues turn);
          message = "idr.connectivity.turn: set exactly one of group and username for each enabled TURN server.";
        }
        {
          assertion = lib.all (s: lib.all (user: user == null || builtins.stringLength user <= 508) s.usernames) (client "turn" turn);
          message = "idr.connectivity.turn: usernames, including the -a or -b suffix for groups, must fit in 508 bytes.";
        }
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
          assertion = !cfg.dht.enable || bootstrap != {};
          message = "idr.connectivity.dht: enable at least one bootstrap node.";
        }
        {
          assertion = !cfg.dht.enable || lib.all (names: !(lib.elem "" names)) (lib.attrValues dhtClients);
          message = "idr.connectivity.publish: DHT client names must not be empty.";
        }
        {
          assertion = lib.all (p: p.optional || p.addresses != [] || p.lan != null || nats != {} || (cfg.dht.enable && p.dhtClient != null) || (top.idr-lib.lab.enable && p.workspaceAddress != null)) (lib.attrValues cfg.peers);
          message = "idr.connectivity: to find a peer at startup, provide addresses, its signed LAN endpoint, NATS or DHT discovery.";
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
      idr.secrets =
        lib.concatMapAttrs (n: endpoint: {
          "${n}" = endpoint.password;
          "${n}-previous" = {
            previousOf = current n;
            inherit (endpoint) retainFor;
          };
        })
        passwords;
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
            ImportCredential = ["idr.workspace-id"];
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
