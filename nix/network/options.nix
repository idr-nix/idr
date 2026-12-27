{
  lib,
  top,
  machine,
  spaces,
  networkd,
  addresses,
  liveLinks,
  linkNames,
  serverAddress,
  forwards,
  resolve,
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib.types) portOrRange transportProtocol;
  optional = type: description:
    mkOption {
      type = types.nullOr type;
      default = null;
      inherit description;
    };
  option = type: default: description: mkOption {inherit type default description;};
  required = option types.bool true "Wait for this resource on startup. A service declaration affects that service alone.";
  interface = types.strMatching "[a-zA-Z0-9_.-]{1,15}";
  ipList = types.listOf types.nonEmptyStr;
  port = {
    enable = option types.bool true "Allow connections on this port or range.";
    proto = mkOption {
      type = transportProtocol;
      description = "Transport protocol.";
    };
    port = mkOption {
      type = portOrRange;
      example = {
        from = 50000;
        to = 60000;
      };
      description = "Destination port or inclusive range.";
    };
  };
  inbound = types.submodule {
    options =
      port
      // {
        localAddresses = option ipList [] "Destination addresses on which local clients in the peer namespace can also reach this port.";
      };
  };
  publish = types.submodule ({name, ...}: {
    options =
      port
      // {
        sources = mkOption {
          type = ipList;
          # Check the merged list after mkIf removes conditional sources.
          # The daemon's v1 format interprets an empty list as unrestricted.
          apply = sources:
            assert lib.assertMsg (sources != [])
            "Network publication '${name}' needs at least one source. Set enable = false to disable it."; sources;
          example = top.idr-lib.allNetworks;
          description = "One or more client addresses or networks allowed to connect.";
        };
        interface = optional interface "Receiving interface in the publishing namespace.";
        address = optional types.nonEmptyStr "Destination address in the publishing namespace, by default all local addresses.";
        targetPort = optional types.port "Port on the receiver for a single published port. Defaults to the original destination port.";
        early = mkOption {
          type = types.bool;
          default = false;
          internal = true;
          description = "Install this management TCP publication during network preparation.";
        };
      };
  });
  route = types.submodule {
    options = {
      enable = option types.bool true "Allow traffic through this route.";
      destinations = mkOption {
        type = types.nonEmptyListOf types.nonEmptyStr;
        description = "Addresses or networks reached through the peer.";
      };
      proto = optional transportProtocol "Restrict the route to this transport protocol.";
      port = optional portOrRange "Restrict the selected protocol to a port or range.";
      interface = optional interface "Required outgoing interface on the peer.";
      priority = option types.ints.unsigned 1000 "Lower priorities win before prefix length, protocol and port specificity.";
      masquerade = option types.bool false "Translate the source to the peer's outgoing address.";
      workspace = mkOption {
        type = types.bool;
        default = false;
        internal = true;
        description = "Only in a local VM, insert the workspace ID between the /48 prefix and the 48-bit machine ID of each destination.";
      };
    };
  };
  proxy = types.submodule {
    options = {
      enable = option types.bool true "Run this socket proxy.";
      proto = option transportProtocol "tcp" "Transport protocol.";
      listenOnPeer = lib.mkEnableOption "listening on the peer and connecting in this namespace";
      listen = optional types.nonEmptyStr "Local listener, as address:port or an absolute Unix stream socket path.";
      target = optional types.nonEmptyStr "Destination in the other namespace, as host:port or an absolute Unix stream socket path.";
      listenGroup = optional types.nonEmptyStr "Group with access to a Unix listener. The default is root only.";
      targetGroup = optional types.nonEmptyStr "Group to use when connecting to a Unix socket.";
      host = optional types.nonEmptyStr "For transparent forwarding, map this DNS name to a local loopback address.";
      port = optional types.port "Port of the transparent proxy, on both sides.";
      idleSeconds = option types.ints.positive 90 "Idle lifetime of a UDP session or an idle TCP proxy process, in seconds. A UDP proxy with `host` resolves the name again when a client's datagrams have gone unanswered for this long.";
      maxConnections = option types.ints.positive 256 "Maximum number of simultaneous connections or UDP clients.";
    };
  };
  dns = {
    nameservers = option ipList [] "DNS servers to query, from the `upstream` namespace or, without one, from `physical`.";
    upstream = optional types.nonEmptyStr "Namespace that resolves names that are not local here, with its own resolver unless `nameservers` is set. Without an upstream or `nameservers`, only local names resolve.";
  };
  tables = types.attrsOf (types.submodule {
    options = {
      family = option (types.enum ["ip" "ip6" "inet" "arp" "bridge"]) "inet" "Address family of the nftables table.";
      content = mkOption {
        type = types.lines;
        description = "Chains, sets and rules inside the named nftables table.";
      };
    };
  });
  link = owner:
    types.submodule ({
      name,
      config,
      options,
      ...
    }: let
      peer = resolve name;
      effective = (liveLinks owner).${peer} or null;
      address = family:
        mkOption {
          type = types.nullOr types.str;
          readOnly = true;
          default =
            if effective == null || (family == "ipv4" && !effective.ipv4)
            then null
            else addresses.${peer}.${family} or null;
          defaultText = lib.literalMD "the peer's address, or null when disabled";
          description = "The other namespace's ${family} address.";
        };
    in {
      config = lib.mkIf (config.ssh != []) (import ./ssh.nix {inherit top lib;} config.ssh);
      options = {
        inherit required;
        ssh = mkOption {
          internal = true;
          default = [];
          description = "SSH endpoints reached through the peer, with their deploy SSH arguments.";
          type = types.listOf (types.submodule {
            options = {
              host = mkOption {
                type = types.nonEmptyStr;
                description = "SSH host, before the arguments apply.";
              };
              port = option types.port 22 "SSH port.";
              sshOpts = option (types.listOf types.str) [] "SSH arguments.";
            };
          });
        };
        explicitRequirement = mkOption {
          type = types.bool;
          internal = true;
          readOnly = true;
          default = options.required.highestPrio < (lib.mkOptionDefault null).priority;
          description = "Whether this declaration requests a link even without traffic grants.";
        };
        inbound = option (types.attrsOf inbound) {} "Named ports or port ranges this namespace accepts from the peer.";
        ipv4.enable = option types.bool false "Request IPv4 addresses on both ends in addition to IPv6.";
        ipv4.peerAddress = address "ipv4";
        ipv6.peerAddress = address "ipv6";
        names = option (types.listOf types.nonEmptyStr) [] "Additional names resolving to the peer inside this namespace.";
        routes = option (types.attrsOf route) {} "Allow traffic through the peer to these destinations.";
        publish = option (types.attrsOf publish) {} "Named ports or port ranges to forward from the peer into this namespace.";
        proxies = option (types.attrsOf proxy) {} "Socket proxies listening here and connecting in the peer namespace.";
        symmetric = option types.bool true "Send replies to published connections back through the incoming link.";
        firewall.input = option types.lines "" "nftables rules for new connections from the peer namespace itself, before checking inbound grants. The clients of a published port do not pass them.";
        firewall.output = option types.lines "" "nftables rules for traffic to the peer, after source validation. What `natSources` translates does not pass them.";
        natSources = mkOption {
          type = types.attrsOf (types.submodule ({name, ...}: {
            options = {
              enable = option types.bool true "Translate traffic from these sources.";
              interface = mkOption {
                type = interface;
                default = name;
                defaultText = lib.literalMD "the entry name";
                description = "Incoming interface.";
              };
              sources = mkOption {
                type = types.nonEmptyListOf types.nonEmptyStr;
                description = "Source addresses or networks on that interface.";
              };
            };
          }));
          default = {};
          description = "Attached sources that can use this link's routes with the namespace's source address.";
        };
        channel = mkOption {
          type = types.nullOr types.raw;
          internal = true;
          default = null;
          description = "Additional address pair reserved by a network provider with its own authorization rules.";
        };
      };
    });
  common = owner: {
    mainTablePrefixes = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "Destinations routed by an attached network before local gateway selection.";
    };
    links = option (types.attrsOf (link owner)) {} "Local links by peer namespace. Either end can request a link.";
    nftables.tables = option tables {} "Additional nftables tables in this network namespace.";
    dns = dns // {zones = option (types.attrsOf (types.submodule {options = dns;})) {} "Forward matching DNS suffixes to these resolvers.";};
    ipv4.enable = option types.bool false "Allocate an IPv4 address in addition to IPv6.";
    ipv4.address = optional types.nonEmptyStr "Override the deterministic IPv4 address.";
    ipv6.address = optional types.nonEmptyStr "Override the deterministic IPv6 address.";
  };
  caps = types.listOf (types.enum ["CAP_NET_ADMIN" "CAP_NET_RAW" "CAP_SYS_ADMIN"]);
in {
  hardware = types.submodule ({name, ...}: {
    options = {
      inherit required;
      name = option interface name "Name inside the destination namespace.";
      namespace = mkOption {
        type = types.nonEmptyStr;
        description = "Namespace to which the machine assigns this interface.";
      };
      kind = option (types.enum ["dedicated" "macvlan" "ipvlan"]) "dedicated" "Move a hardware interface or create a virtual one.";
      match.macAddress = optional (types.strMatching "([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}") "MAC address of a dedicated interface.";
      parent = optional interface "Parent device in the uplink namespace for a virtual interface.";
      mode = optional (types.strMatching "[a-z0-9]+") "Virtual device mode. Defaults to l2 for ipvlan and bridge for macvlan.";
      addresses = option ipList [] "Static addresses in CIDR notation, set without duplicate address detection. Use networkd.networks on the namespace for further configuration.";
    };
  });
  namespace = types.submodule ({name, ...}: {
    options =
      common (resolve name)
      // {
        firewall.uplinkInput = option types.lines "" "nftables rules for incoming traffic on assigned interfaces and networkd devices in this private namespace.";
        networkd.networks = option (networkd.networks.type or types.attrs) {} "Native systemd.network.networks settings in this namespace.";
        networkd.netdevs = option (networkd.netdevs.type or types.attrs) {} "Native systemd.network.netdevs settings in this namespace.";
      };
  });
  service = name:
    mkOption {
      default = {};
      description = "Network placement and requirements of a modular service.";
      type = types.submodule ({config, ...}: {
        options =
          common config.namespace
          // {
            placement = optional (types.enum ["root" "physical"]) "Use the root namespace or the one holding the physical uplinks.";
            join = optional types.nonEmptyStr "Join a declared namespace by name, sharing its network and DNS.";
            namespace = mkOption {
              type = types.str;
              readOnly = true;
              default = resolve (
                if config.join != null
                then config.join
                else if config.placement != null
                then config.placement
                else if machine.providers ? ${name}
                then name
                else "root"
              );
              defaultText = lib.literalMD "effective namespace";
              description = "Name of the network namespace in which this service runs.";
            };
            resolver = mkOption {
              type = types.nullOr types.str;
              readOnly = true;
              default =
                if machine.enable && !lib.elem config.namespace ["root" "physical"]
                then serverAddress
                else null;
              defaultText = lib.literalMD "the private namespace's IDR resolver address, or null elsewhere";
              description = "IPv6 address for clients that query the private namespace's resolver directly.";
            };
            interfaces = option (types.attrsOf (types.submodule {options = {inherit required;};})) {} "Required interfaces from the machine's idr.network.interfaces.";
            proxyHosts = mkOption {
              internal = true;
              type = types.attrsOf (types.listOf types.str);
              default = {};
              description = "Loopback names for transparent sockets managed by the service in its private namespace.";
            };
            transparentHosts = mkOption {
              type = types.raw;
              readOnly = true;
              internal = true;
              default =
                lib.mapAttrs (_: h: lib.unique (lib.concatLists (lib.attrValues h)))
                (machine.proxyHosts // {physical = machine.proxyHosts.${resolve "physical"} or {};});
              description = "Names with transparent local proxies, by listening namespace.";
            };
            localAddresses = mkOption {
              type = types.raw;
              internal = true;
              readOnly = true;
              default = addresses.${config.namespace};
              description = "Effective addresses on idr-local in this namespace.";
            };
            effectiveUplinkRoutes = mkOption {
              type = types.raw;
              readOnly = true;
              internal = true;
              default = spaces.${config.namespace}.links.${resolve "physical"}.routes or [];
              description = "Direct routes through the physical uplink from this namespace.";
            };
            forwardsDNS = mkOption {
              type = types.raw;
              readOnly = true;
              internal = true;
              default = forwards config.namespace;
              description = "Whether this namespace can have a DNS upstream for a given name.";
            };
            localDestinations = mkOption {
              type = types.raw;
              internal = true;
              readOnly = true;
              default =
                lib.concatLists (lib.mapAttrsToList (peer: link:
                  map (host: {
                    inherit host;
                    ports = (liveLinks peer).${config.namespace}.inbound;
                  }) (link.names ++ link.ips))
                (linkNames config.namespace))
                ++ map (p: p.local) (lib.filter (p: p.src == config.namespace && p.local != null) machine.activeProxies);
              description = "Local peer names and addresses with their inbound grants.";
            };
            proxyTargets = mkOption {
              type = types.raw;
              internal = true;
              readOnly = true;
              default = lib.filter (p: p.dst == config.namespace && !lib.hasPrefix "/" p.target) machine.activeProxies;
              description = "Socket proxies connecting from this namespace.";
            };
            localInbound = mkOption {
              type = types.raw;
              internal = true;
              readOnly = true;
              default = lib.mapAttrs (_: link: link.inbound) (liveLinks config.namespace);
              description = "Effective inbound grants by local peer namespace.";
            };
            published = mkOption {
              type = types.listOf types.raw;
              readOnly = true;
              default = let
                publications =
                  if machine.providers ? ${name} || config.join != null || config.placement != null
                  then lib.concatMap (l: l.publish) (lib.attrValues (spaces.${config.namespace}.links or {}))
                  else lib.concatMap (l: top.idr-lib.enabledValues l.publish) (lib.attrValues config.links);
              in
                map (p: {
                  inherit (p) proto;
                  port =
                    if p.targetPort == null
                    then p.port
                    else p.targetPort;
                })
                publications;
              defaultText = lib.literalMD "ports exposed by publications in this namespace";
              description = "Receiver ports that other namespaces publish, after any port translation.";
            };
            confine = option types.bool true "Confine the service to its own or joined namespace. Disable for a program that creates namespaces.";
            units = option (types.listOf types.nonEmptyStr) [] "Additional systemd.services units that share this service's network placement.";
            keepCapabilities.service = option caps [] "Network capabilities the main unit may retain under confinement.";
            keepCapabilities.services = option (types.attrsOf caps) {} "Network capabilities additional units may retain, by unit name.";
            restartOnAddressChange = option types.bool false "Restart the running main unit on reassignment of the provider's address.";
            restartUnitsOnAddressChange = option (types.listOf types.nonEmptyStr) [] "Additional running units to restart on reassignment of the provider's address.";
            onResolversChange = option (types.enum ["none" "restart" "reload"]) "none" "How running units pick up a changed resolver file.";
          };
      });
    };
}
