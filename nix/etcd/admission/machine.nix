# Runs the registration of host members' clients on both ends. The programs
# keep their UDP sockets in the namespace with the uplinks and their WireGuard
# interfaces in the namespace of the service that uses them. A proxy on its
# member's own machine gets a link between the two namespaces instead.
top: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  identity = import ./identity.nix top;
  inherit (import ../host-names.nix {inherit top;}) serves;
  physical = config.idr.network.physical.units;
  inherit (top.idr-lib) hardening;
  package = pkgs.callPackage ./. {};
  command = lib.getExe package;
  collecting = config.idr.telemetry.collecting or false;
  # Fits every path, as WireGuard's default does.
  fallbackMTU = 1420;

  services = top.idr-lib.concatMapServices (unit: service: [{inherit unit service;}]) config.system.services;
  servers = lib.concatMap ({
    unit,
    service,
  }:
    lib.optional (service.idr.etcd.clients or {} != {}) (let
      etcd = service.idr.etcd;
      net = etcd.clientNetwork;
    in {
      inherit unit net;
      inherit (etcd) cluster clientPort;
      member = etcd.name;
      namespace = service.idr.network.namespace;
      name = "${unit}-clients";
      interface = identity.serverInterface etcd.cluster etcd.name;
      groups =
        lib.mapAttrs (group: settings: rec {
          inherit settings;
          connection = identity.connection {
            inherit (etcd) cluster;
            inherit (net) publicKey;
            member = etcd.name;
            inherit group;
          };
          secrets = [settings.psk config.idr.secrets."${connection}-previous-psk"];
        })
        etcd.clients;
    }))
  services;
  label = {
    cluster,
    member,
    ...
  }: "${cluster}@${member}";
  members = lib.listToAttrs (lib.concatMap ({
    unit,
    service,
  }: let
    inherit (service.idr) etcd;
  in
    lib.optional ((service.idr.etcd.mode or null) == "host") (lib.nameValuePair (label {
        inherit (etcd) cluster;
        member = etcd.name;
      }) {
        inherit unit etcd;
        namespace = service.idr.network.namespace;
      }))
  services);
  proxies = lib.concatMap ({
    unit,
    service,
  }: let
    given = kind: lib.filter (endpoint: endpoint != null) (map (endpoint: endpoint.${kind} or null) (lib.attrValues (service.idr.etcd.proxy.endpoints or {})));
    # Names alone decide. The keys can depend on idr.secrets, whose names
    # depend on this. An assertion compares the rest.
    hosts = lib.partition (endpoint: members ? ${label endpoint}) (given "host");
    own = hosts.right;
    local = own ++ given "local";
    endpoints = hosts.wrong;
  in
    lib.optional (local ++ endpoints != []) {
      inherit unit own local endpoints;
      namespace = service.idr.network.namespace;
      name = "${unit}-registration";
    })
  services;
  clients = lib.filter (proxy: proxy.endpoints != []) proxies;
  # Each proxy with a member on this machine that it names.
  links = lib.concatMap (proxy:
    lib.concatMap (endpoint:
      lib.optional (members ? ${label endpoint}) {
        inherit proxy;
        member = members.${label endpoint};
      })
    proxy.local)
  proxies;
  # Whether an endpoint is what the member on this machine exports.
  exported = endpoint: let
    inherit (members.${label endpoint}) etcd;
  in
    etcd.clients
    ? ${endpoint.group}
    && lib.all (field: endpoint.${field} == etcd.clients.${endpoint.group}.endpoint.host.${field}) ["publicKey" "serverAddress" "clientPort"];
  extended = mkOption {
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [
        ({options, ...}: {
          options.services = extended;
          config = lib.optionalAttrs (options ? idr.etcd.proxy.localMembers) {
            idr.etcd.proxy.localMembers =
              lib.mapAttrs (_: member: "http://[${config.idr.network.addresses.${member.namespace}.ipv6}]:${toString member.etcd.clientPort}") members;
          };
        })
      ];
    });
  };
  # Several proxies on a machine can use one group of a member.
  peers = lib.listToAttrs (map (endpoint: lib.nameValuePair (identity.connection endpoint) endpoint) (lib.concatMap (client: client.endpoints) clients));
  served = lib.concatMapAttrs (_: server: lib.mapAttrs' (_: group: lib.nameValuePair group.connection group) server.groups) (lib.listToAttrs (map (server: lib.nameValuePair server.unit server) servers));
  peerSecrets = endpoint: let
    connection = identity.connection endpoint;
  in [config.idr.secrets."${connection}-psk" config.idr.secrets."${connection}-peer-previous-psk"];
  paths = map (secret: toString secret.path);
  pin = namespace: "/run/netns/idr-${namespace}";
  runtime = name: "idr-${lib.replaceStrings ["@"] ["-"] name}";
  metrics = name: "/run/${runtime name}/registration.prom";

  # In-tunnel probes of the machine's WireGuard MTU management.
  echo = "icmpv6 type echo-request @th,64,64 0x6964722d6d747531 accept";
  # What the namespace's other rules allow does not reach these interfaces.
  table = interfaces: input: output: let
    set = "{ ${lib.concatMapStringsSep ", " builtins.toJSON interfaces} }";
  in {
    family = "inet";
    content = ''
      chain input {
        type filter hook input priority filter - 5; policy accept;
        iifname != ${set} accept
        ct state established,related accept
        ct state invalid drop
        ${input}
        counter drop
      }
      chain forward {
        type filter hook forward priority filter - 5; policy accept;
        iifname ${set} counter drop
        oifname ${set} counter drop
      }
      chain output {
        type filter hook output priority filter - 5; policy accept;
        oifname != ${set} accept
        ct state established,related accept
        ${output}
        counter drop
      }
    '';
  };

  daemon = {
    name,
    unit,
    namespace,
    prefix,
    role,
    description,
    settings,
    secrets,
  }: let
    targets = lib.unique (map (secret: secret.restartTarget) secrets);
    network = ["idr-network-prepare.service"];
  in {
    # Outlives restarts of the program, which leave the sessions in place, and
    # removes the interfaces with the last of its clients or members.
    "${name}-interface" = {
      description = "Hold the WireGuard interfaces of ${name}";
      after = network;
      wants = network;
      restartIfChanged = false;
      path = [pkgs.iproute2];
      serviceConfig = hardening.network {
        AmbientCapabilities = ["CAP_NET_ADMIN"];
        NetworkNamespacePath = pin namespace;
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.getExe' pkgs.coreutils "true";
        ExecStop = "${command} retire ${prefix}";
      };
    };
    ${name} = physical.service {
      inherit description;
      path = [pkgs.iproute2 pkgs.util-linux pkgs.wireguard-tools];
      requires = ["${name}-interface.service"];
      after = network ++ ["${name}-interface.service"] ++ targets;
      wants = network ++ targets;
      # The member keeps its address meanwhile.
      stopIfChanged = false;
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = hardening.network {
        AmbientCapabilities =
          ["CAP_NET_ADMIN" "CAP_SYS_ADMIN"]
          ++ lib.optional ((settings.registrationPort or 1024) < 1024) "CAP_NET_BIND_SERVICE";
        RestrictNamespaces = "net";
        # setpriv gives up CAP_SYS_ADMIN before the program reads any datagram.
        SystemCallFilter = hardening.systemCallFilter ++ ["capset"];
        Type = "notify";
        # The directory of the namespace is private to root.
        OpenFile = "${pin namespace}:namespace:read-only";
        ExecStart = "${command} open-${role} ${pkgs.writeText "${name}.json" (builtins.toJSON (settings
          // {
            version = 1;
            metrics =
              if collecting
              then metrics name
              else null;
          }))}";
        SupplementaryGroups = lib.unique (map (secret: secret.group) secrets);
        RuntimeDirectory = runtime name;
        RuntimeDirectoryMode = "0700";
        TimeoutStartSec = "1min";
        Restart = "always";
        RestartSec = 2;
      };
    };
    ${unit} = {
      wants = ["${name}.service"];
      after = ["${name}.service"];
    };
  };

  serve = server:
    daemon {
      inherit (server) name unit namespace;
      prefix = server.interface;
      role = "server";
      description = "Register clients of etcd ${server.cluster}@${server.member}";
      secrets = [server.net.privateKey] ++ lib.concatMap (group: group.secrets) (lib.attrValues server.groups);
      settings = {
        inherit (server) interface cluster member;
        inherit (server.net) address publicKey registrationPort;
        port = server.net.wireguardPort;
        privateKey = toString server.net.privateKey.path;
        groups =
          lib.mapAttrs (_: group: {
            secrets = paths group.secrets;
            limit = group.settings.maxRegistrations;
            graceSeconds = group.settings.confirmSeconds;
            inherit (group.settings) idleSeconds;
          })
          server.groups;
      };
    };
  connect = client:
    daemon {
      inherit (client) name unit namespace;
      prefix = identity.clientPrefix;
      role = "client";
      description = "Register ${client.unit} with its etcd members";
      secrets = lib.concatMap peerSecrets client.endpoints;
      settings = {
        prefix = identity.clientPrefix;
        endpoints = lib.listToAttrs (map (endpoint:
          lib.nameValuePair (identity.clientInterface endpoint.cluster endpoint.member) {
            connection = identity.connection endpoint;
            inherit (endpoint) cluster member group publicKey registrationPort;
            address = endpoint.serverAddress;
            port = endpoint.wireguardPort;
            secrets = paths (peerSecrets endpoint);
          })
        client.endpoints);
      };
    };
  daemons = map serve servers ++ map connect clients;
  active = servers != [] || clients != [];

  ports = lib.concatMap (server: [server.net.wireguardPort server.net.registrationPort]) servers;
  interfaces = client: map (endpoint: identity.clientInterface endpoint.cluster endpoint.member) client.endpoints;
  mtu = namespace: interface:
    lib.nameValuePair "${interface}-${top.idr-lib.shortHash 8 namespace}" {inherit namespace interface fallbackMTU;};
in {
  key = toString ./machine.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "etcd clients pin the member's WireGuard public key. Replace one member identity at a time."
      (map (server: server.net.privateKey) servers))
    (top.idr-lib.blockSecretRotation "A generated etcd client PSK needs more than a day of overlap. Increase previousPskSeconds."
      (lib.concatMap (group: lib.optional (group.previousPskSeconds <= 86400) group.psk)
        (map (group: group.settings) (lib.attrValues served) ++ lib.attrValues peers)))
  ];

  options.system.services = extended;

  config = lib.mkMerge [
    {
      assertions =
        [
          {
            assertion = lib.allUnique ports;
            message = "Host etcd members on one machine need distinct clientNetwork.wireguardPort and clientNetwork.registrationPort.";
          }
        ]
        ++ map (end: {
          assertion = !(lib.elem end.namespace ["root" "physical"]);
          message = "${end.unit} needs a private network namespace for its etcd clients or members.";
        }) (servers ++ proxies ++ map (link: link.member) links)
        ++ map (proxy: {
          assertion = lib.allUnique (map label (proxy.local ++ proxy.endpoints));
          message = "${proxy.unit} has several endpoints for one member of an etcd cluster.";
        })
        proxies
        ++ lib.concatMap (proxy:
          map (endpoint: {
            assertion = members ? ${label endpoint};
            message = "${proxy.unit} uses the localEndpoint of etcd ${label endpoint}, which does not run on this machine. Give it the endpoint of one of the member's client groups.";
          })
          proxy.local
          ++ map (endpoint: {
            assertion = exported endpoint;
            message = "${proxy.unit} has an endpoint for etcd ${label endpoint}, which runs on this machine but exports another public key, address, port or client group. Take the endpoint from the member's own configuration, or give one of the two members another name.";
          })
          proxy.own)
        proxies
        ++ map (link: {
          assertion = (serves link.member.etcd).http;
          message = "${link.proxy.unit} needs private HTTP on the etcd member ${link.member.unit}, which serves only HTTPS. Declare a client group in its idr.etcd.clients.";
        })
        links;

      # The member accepts the proxy's namespace on its client port, and
      # nothing in return.
      idr.network.namespaces = lib.mkMerge (map (link: {
          ${link.member.namespace}.links.${link.proxy.namespace}.inbound.etcd-client = {
            proto = "tcp";
            port = link.member.etcd.clientPort;
          };
        })
        links);
    }
    (lib.mkIf active {
      boot.kernelModules = ["wireguard"];
      systemd.services = lib.mkMerge daemons;
      # Each end keeps the key before a change for itself.
      idr.secrets =
        lib.mapAttrs' (connection: group:
          lib.nameValuePair "${connection}-previous-psk" {
            previousOf = group.settings.psk;
            retainFor = group.settings.previousPskSeconds;
          })
        served
        // lib.concatMapAttrs (connection: endpoint: {
          "${connection}-psk" = endpoint.psk;
          "${connection}-peer-previous-psk" = {
            previousOf = config.idr.secrets."${connection}-psk";
            retainFor = endpoint.previousPskSeconds;
          };
        })
        peers;
      idr.connectivity = {
        enable = true;
        allowedPorts = ports;
        publish = lib.mkMerge (map (server:
          lib.mapAttrs' (_: group:
            lib.nameValuePair group.connection {
              inherit (group.settings) psk;
              previousPsk = lib.last group.secrets;
              ports = [server.net.wireguardPort];
              setupPorts = [server.net.registrationPort];
            })
          server.groups)
        servers);
        peers =
          lib.mapAttrs (connection: endpoint: {
            psk = config.idr.secrets."${connection}-psk";
            previousPsk = lib.last (peerSecrets endpoint);
            inherit (endpoint) addresses lan workspaceAddress port;
            ports = [endpoint.wireguardPort];
            setupPorts = [endpoint.registrationPort];
          })
          peers;
      };
      idr.network = {
        namespaces = lib.mkMerge (map (server: {
            ${server.namespace}.nftables.tables.etcd_clients =
              table [server.interface] ''
                ip6 daddr ${server.net.address} tcp dport ${toString server.clientPort} accept
                ip6 daddr ${server.net.address} ${echo}
              ''
              echo;
          })
          servers
          ++ map (client: {
            ${client.namespace}.nftables.tables.etcd_members =
              table (interfaces client) echo
              (lib.concatMapStringsSep "\n" (endpoint: ''
                  oifname "${identity.clientInterface endpoint.cluster endpoint.member}" ip6 daddr ${endpoint.serverAddress} tcp dport ${toString endpoint.clientPort} accept
                '')
                client.endpoints
                + echo);
          })
          clients);
        wireguardMTU.interfaces =
          lib.listToAttrs (map (server: mtu server.namespace server.interface) servers
            ++ lib.concatMap (client: map (mtu client.namespace) (interfaces client)) clients);
        physical.reservedPorts = lib.mkIf physical.enabled (map (port: {
            proto = "udp";
            inherit port;
          })
          ports);
      };
    })
    (lib.optionalAttrs (options ? idr.telemetry) (lib.mkIf active {
      idr.telemetry.sources.idr-etcd-registration = {
        units = lib.concatMap (end: ["${end.name}.service" "${end.name}-interface.service"]) (servers ++ clients);
        metrics = lib.listToAttrs (map (end:
          lib.nameValuePair (runtime end.name) {
            format = "prometheus";
            file = metrics end.name;
          }) (servers ++ clients));
        alerts.idr-etcd-registration.rules = lib.mapAttrsRecursive (_: lib.mkDefault) (import ./alerts.nix);
      };
    }))
  ];
}
