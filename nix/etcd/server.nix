top: {
  config,
  lib,
  options,
  pkgs,
  utils,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) hardening;
  physical = config.idr.network.physical.units;
  manager =
    if physical.enabled
    then "idr-physical-networkd"
    else "systemd-networkd";
  inherit (import ./host-names.nix {inherit top;}) peerPort membershipPort namespace address peerURL serves tlsGroup tlsState tlsUnit;
  controller = import ./controller.nix {inherit top lib config;};
  cfg = config.idr.etcd;
  metrics = import ./metrics.nix lib;
  turn = import ./turn.nix {inherit top;};
  connectivity = config.idr.connectivity;
  members = top.idr-lib.concatMapServices (unit: service:
    lib.optional ((service.idr.etcd.mode or null) == "host") (service.idr.etcd // {inherit unit;}))
  config.system.services;
  hasMembers = members != [];
  # A lone member needs no private network for Raft. Services can import their
  # peers from the machine configuration, so enabling networkd or
  # nftables must not depend on them.
  raft = cfg.privateNetwork.peers != [] && cfg.enable;
  linked = lib.filter (instance: (serves instance).https || instance.peers != {}) members;
  instances = lib.listToAttrs (map (instance: lib.nameValuePair "${instance.cluster}@${instance.name}" instance) members);
  clustered = lib.filter (instance: instance.peers != {}) members;
  # The start of a controller includes its run, except while the local
  # member waits for a quorum. The member's metrics are in its namespace.
  controllerStartup = instance: let
    url = metrics.local instance;
  in
    lib.genAttrs (lib.optional ((cfg.clusters.${instance.cluster}.rbac or null) != null && url != "") "idr-etcd-rbac-${instance.cluster}") (_: {
      after = ["${instance.unit}.service"];
      environment.IDR_ETCD_AWAIT_QUORUM = "1";
      serviceConfig = {
        Type = lib.mkForce "exec";
        ExecStartPost = [
          ("+"
            + utils.escapeSystemdExecArgs [
              (lib.getExe' pkgs.util-linux "nsenter")
              "--net=/run/idr-network/namespaces/${namespace instance}/namespace"
              admission
              "rbac-startup"
              url
            ])
        ];
      };
    });
  network = {
    options,
    config,
    ...
  }: {
    options.services = services;
    config = lib.optionalAttrs (options ? idr.etcd.mode) (lib.mkIf (config.idr.etcd.mode == "host") {
      idr.network.join = lib.mkIf cfg.enable (namespace config.idr.etcd);
      idr.etcd.ipv6Prefix = cfg.privateNetwork.ipv6Prefix;
      idr.etcd.awaitAuthentication = lib.mkDefault (config.idr.etcd.membershipCoordinator != null || (cfg.clusters.${config.idr.etcd.cluster}.rbac or null) != null);
      idr.etcd.clientNetwork = {
        lan = lib.mkIf connectivity.lan.advertise (lib.mkDefault connectivity.lan.endpoint);
        port = lib.mkDefault connectivity.listenPort;
        addresses = lib.mkDefault connectivity.publicAddresses;
        workspaceAddress = lib.mkDefault connectivity.workspaceAddress;
      };
      systemd.service.enable = lib.mkIf (!cfg.enable) false;
    });
  };
  services = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submoduleWith {
      class = "service";
      modules = [network];
    });
  };
  interface = "idr-etcd-wg";
  fallbackMTU = 1420;
  coordinates = instance: instance.membershipCoordinator == instance.name && instance.initialClusterState == "existing";
  coordinators = lib.optionalAttrs raft (lib.filterAttrs (_: coordinates) instances);
  controllers = lib.filterAttrs (_: instance: (cfg.clusters.${instance.cluster}.rbac or null) != null) coordinators;
  roster = instance:
    pkgs.writers.writeJSON "etcd-${instance.cluster}-peers.json" {
      inherit (instance) name;
      url = peerURL instance.address;
      peers = lib.mapAttrs (_: peer: peerURL peer.address) instance.peers;
    };
  # NixOS leaves active sockets bound to their old address on a switch.
  listener = kind: port: instance: rec {
    address = "[${instance.address}]:${toString port}";
    unit = "idr-etcd-${kind}-${instance.cluster}-${top.idr-lib.shortHash 16 (builtins.toJSON [physical.enabled address])}";
  };
  admissionListener = listener "admit" membershipPort;
  admissionUnit = instance: (admissionListener instance).unit;
  # Apart from admission, which waits for the RBAC controller, and with it for
  # the restart of the member itself.
  turnListener = listener "turn" turn.port;
  turnMembers = lib.optionals raft clustered;
  turnSocket = instance: let
    early = ["sysinit-reactivation.target"];
    socket = peerSocket (turnListener instance) {};
  in
    socket
    // {
      value = lib.mkMerge [
        socket.value
        {
          before = early;
          wantedBy = early;
        }
      ];
    };
  peerSocket = listener: settings:
    lib.nameValuePair listener.unit (physical.socket {
      wantedBy = ["sockets.target"];
      listenStreams = [listener.address];
      socketConfig =
        {
          FreeBind = true;
          Accept = true;
        }
        // settings;
    });
  admission = pkgs.writers.writeNu "idr-etcd-admit" (builtins.readFile ./membership.nu);
  # Run an operator's request with admission's network, trust and credential.
  # The transient unit also serializes retirements on this coordinator.
  retire = instance: let
    service = config.systemd.services."${admissionUnit instance}@";
    # Prefer the coordinator itself when the controller can also use the
    # member being retired. Its client endpoint disappears with the member.
    own = config.systemd.services.${instance.unit}.environment.ETCD_ADVERTISE_CLIENT_URLS;
    client = lib.filterAttrs (key: _: lib.hasPrefix "ETCDCTL_" key) service.environment;
    environment =
      client
      // lib.optionalAttrs (lib.elem own (lib.splitString "," client.ETCDCTL_ENDPOINTS)) {
        ETCDCTL_ENDPOINTS = own;
      };
    properties = lib.filterAttrs (key: _:
      lib.elem key [
        "NetworkNamespacePath"
        "Group"
        "InaccessiblePaths"
        "BindReadOnlyPaths"
        "LoadCredential"
      ])
    service.serviceConfig;
    flags =
      lib.concatLists (lib.mapAttrsToList (key: values: map (value: "--property=${key}=${value}") (lib.toList values)) properties)
      ++ lib.mapAttrsToList (key: value: "--setenv=${key}=${value}") environment;
    worker = pkgs.writers.writeNu "idr-etcd-retire" {
      makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [cfg.clusters.${instance.cluster}.rbac.package pkgs.curl])];
    } (builtins.readFile ./retire.nu);
  in
    pkgs.writers.writeNu "idr-etcd-retire-${instance.cluster}" ''
      def --wrapped main [...args: string] {
        let flags = ${builtins.toJSON flags}
        exec ${config.systemd.package}/bin/systemd-run --quiet --collect --wait --pipe --unit=idr-etcd-retire-${instance.cluster} --property=DynamicUser=yes ...$flags -- ${worker} ${roster instance} ...$args
      }
    '';
  deviceUnit =
    if physical.enabled
    then "${manager}.service"
    else "sys-subsystem-net-devices-${utils.escapeSystemdPath interface}.device";
  privateKey = "idr-etcd-private-key";
  peerKey = index: "idr-etcd-peer-${toString index}";
  networkSecrets =
    {${privateKey} = cfg.privateNetwork.privKey;}
    // lib.listToAttrs (lib.imap0 (index: peer:
      lib.nameValuePair (peerKey index) peer.psk)
    cfg.privateNetwork.peers);
  networkCredentials = lib.mapAttrsToList (name: secret: "${name}:${secret.path}") networkSecrets;
  # A pair of hosts that gets no answer at the configured endpoint finds each
  # other through machine connectivity, under a name that both derive from the
  # members that they declare of each other, in the clusters that both have
  # members in. Their keys would not do: the names of idr.secrets depend on
  # these names. A peer is looked for where its endpoint says how: on the
  # local network or as a VM. Any other peer has only its configured endpoint,
  # or calls this host where it has none, and its host needs no machine
  # connectivity for it. Which peers are looked for does not depend on their
  # addresses: a project may take these from its deploy nodes, which are
  # evaluated with this machine's units.
  raftGroup = listener: caller: "etcd-raft-${top.idr-lib.shortHash 32 (builtins.toJSON [listener caller])}";
  hosted = cluster: lib.sort lib.lessThan (map (instance: instance.name) (lib.filter (instance: instance.cluster == cluster) members));
  shared = peer: lib.filterAttrs (cluster: names: names != [] && hosted cluster != []) peer.etcdPeers;
  here = peer: lib.mapAttrs (cluster: _: hosted cluster) (shared peer);
  there = peer: lib.mapAttrs (_: lib.sort lib.lessThan) (shared peer);
  literal = address: top.idr-lib.isIPv4 address || top.idr-lib.isIPv6 address;
  fixed = peer: peer.endpoint.address != null;
  found = lib.filter (peer: shared peer != {} && (peer.endpoint.lan != null || peer.endpoint.workspaceAddress != null)) cfg.privateNetwork.peers;
  configuredEndpoint = peer: "${top.idr-lib.normalizeHost peer.endpoint.address}:${toString peer.endpoint.port}";
  hostSettings = pkgs.writers.writeJSON "idr-etcd-hosts.json" {
    version = 1;
    inherit interface;
    transport = ["${connectivity.ipv6Prefix}::/48" "${connectivity.ipv4Prefix}.0.0/16"];
    peers =
      map (peer: {
        name = raftGroup (there peer) (here peer);
        publicKey = peer.pubKey;
        inherit (peer.endpoint) port;
        addresses = lib.concatLists (lib.mapAttrsToList (cluster: map (address cfg.privateNetwork.ipv6Prefix cluster)) peer.etcdPeers);
        configured =
          if fixed peer
          then {
            host = peer.endpoint.address;
            endpoint = configuredEndpoint peer;
          }
          else null;
      })
      found;
  };
  networkTargets = lib.unique (map (secret: secret.restartTarget) (lib.attrValues networkSecrets));
  # A member with a certificate authority issues its own certificate, as root,
  # into a directory whose served files etcd's group reads.
  issuing = lib.filterAttrs (_: instance: instance.ca != null) instances;
  collecting = config.idr.telemetry.collecting or false;
  # Kept over a reboot with the certificate that the member serves, so that its
  # expiry is still read while issuing fails.
  metricsFile = name: "${tlsState name}.prom";
  issueCertificate = pkgs.writers.writeNu "idr-etcd-issue-certificate" (builtins.readFile ./issue-certificate.nu);
  issueLock = import ./certificate-lock.nix {inherit lib pkgs;} "tls" (lib.attrNames issuing);
  # One run at a time: at a start or a changed authority, and each day.
  issue = name: instance:
    utils.escapeSystemdExecArgs (issueLock.command name
      ++ [
        issueCertificate
        (tlsState name)
        "${instance.ca.caCert}"
        (instance.ca.caChain or "")
        (lib.boolToString (instance.ca.isRoot or false))
        (tlsGroup name)
        (toString instance.crossCertificates)
        (toString instance.certDays)
        (lib.optionalString collecting (metricsFile name))
        instance.publicHostname
      ]);
  issueUnit = name: instance: {
    path = [pkgs.openssl pkgs.coreutils];
    serviceConfig = hardening.service {
      Type = "oneshot";
      # Root owns the signing state. As a member of the reader group it
      # can give etcd the served files without CAP_CHOWN.
      DynamicUser = false;
      SupplementaryGroups = [(tlsGroup name)];
      SystemCallFilter = hardening.systemCallFilter ++ ["@chown"];
      PrivateNetwork = true;
      RestrictAddressFamilies = ["AF_UNIX"];
      ReadWritePaths = ["/var/lib/idr-etcd-tls"];
      LoadCredential = ["authority:${instance.ca.caKey.path}"];
      ExecStart = issue name instance;
    };
  };
  memberLink = instance: let
    peers = lib.mapAttrsToList (_: peer: peer.address) instance.peers;
    inherit (serves instance) https;
    client = {
      proto = "tcp";
      port = instance.publicPort;
    };
    loopback = "[::1]:${toString instance.publicPort}";
    localHosts = lib.attrNames (lib.filterAttrs (ip: names:
      ip != "::1" && lib.elem instance.publicHostname names)
    config.networking.hosts);
  in {
    ipv4.enable = https;
    inbound.client = lib.mkIf https (client // {localAddresses = lib.unique (["127.0.0.1"] ++ localHosts);});
    proxies.client = lib.mkIf https {
      listenOnPeer = true;
      listen = loopback;
      target = loopback;
    };
    publish = {
      client = lib.mkIf (https && instance.allowedIPs != []) (client // {sources = instance.allowedIPs;});
      peer = lib.mkIf (peers != []) {
        inherit interface;
        address = instance.address;
        sources = peers;
        proto = "tcp";
        port = peerPort;
      };
    };
    routes = {
      peer = lib.mkIf (peers != []) {
        inherit interface;
        proto = "tcp";
        port = peerPort;
        destinations = peers;
      };
      membership = lib.mkIf (instance.membershipCoordinator != null && instance.peers ? ${instance.membershipCoordinator} && instance.initialClusterState == "existing") {
        inherit interface;
        proto = "tcp";
        port = membershipPort;
        destinations = [instance.peers.${instance.membershipCoordinator}.address];
      };
      turn = lib.mkIf (peers != []) {
        inherit interface;
        proto = "tcp";
        inherit (turn) port;
        destinations = peers;
      };
    };
  };
  # A shared WireGuard interface can have several source addresses. The
  # remote coordinator must see the address belonging to this member.
  peerNat = instance: let
    local = config.idr.network.addresses.${namespace instance}.ipv6;
  in ''oifname "${interface}" ip6 saddr ${local} snat to ${instance.address}'';
  rules = let
    fromPeers = port:
      lib.concatMap (instance:
        map (peer: {
          source = peer.address;
          destination = instance.address;
          inherit interface port;
          protocol = "tcp";
        }) (lib.attrValues instance.peers));
  in
    (map (peer: {
        source = peer.endpoint.address;
        protocol = "udp";
        port = cfg.privateNetwork.listenPort;
      })
      (lib.filter fixed cfg.privateNetwork.peers))
    # A peer without an address calls from wherever it is.
    ++ lib.optional (lib.any (peer: !fixed peer) cfg.privateNetwork.peers) {
      protocol = "udp";
      port = cfg.privateNetwork.listenPort;
    }
    ++ fromPeers membershipPort (lib.attrValues coordinators)
    ++ fromPeers turn.port turnMembers;
  inputRules = lib.concatMapStringsSep "\n" (rule: let
    family =
      if lib.hasInfix ":" rule.source
      then "ip6"
      else "ip";
  in
    lib.optionalString (rule ? interface) ''iifname "${rule.interface}" ''
    + lib.optionalString (rule ? source) "${family} saddr ${rule.source} "
    + lib.optionalString (rule ? destination) "${family} daddr ${rule.destination} "
    + "${rule.protocol} dport ${toString rule.port} accept")
  rules;
in {
  imports = [
    (top.idr-lib.blockSecretRotation "The etcd Raft network accepts just one WireGuard key and PSK per peer."
      (lib.optionals raft (lib.attrValues networkSecrets)))
  ];
  options.system.services = services;
  options.idr.etcd.enable = mkOption {
    type = types.bool;
    default =
      cfg.privateNetwork.peers
      != []
      || lib.any (cluster: cluster.rbac != null) (lib.attrValues cfg.clusters)
      || lib.any (proxy: proxy.enable) (lib.attrValues cfg.proxy)
      || hasMembers;
    defaultText = "Enabled when host members, proxies, or RBAC are configured.";
    description = "Whether to enable the configured etcd services.";
  };
  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = lib.length members == lib.length (lib.attrNames instances);
          message = "etcd members on a machine must have distinct cluster and member name pairs.";
        }
      ];
    }
    (lib.optionalAttrs (options ? idr.secrets-issuer-retention) {
      # Until the last host switches it can still issue a full-lifetime
      # leaf. Allow one day for rollout and two for deployment delays.
      idr.secrets-issuer-retention = lib.optionals cfg.enable (lib.concatMap (member:
        lib.optional (member.ca ? caChain) {
          file = member.ca.sopsFile;
          key = member.ca.name;
          seconds = (member.certDays + 3) * 86400;
        }) (lib.attrValues issuing));
    })
    {
      idr.etcd.privateNetwork.endpoint = {
        port = cfg.privateNetwork.listenPort;
        connectivityPort = connectivity.listenPort;
        lan =
          if connectivity.lan.advertise
          then connectivity.lan.endpoint
          else null;
        inherit (connectivity) workspaceAddress;
      };
    }
    (lib.mkIf (cfg.enable && hasMembers) {systemd.services = lib.mkMerge (map controllerStartup clustered);})
    (lib.mkIf (cfg.enable && hasMembers) {
      assertions =
        lib.mapAttrsToList (name: instance: {
          assertion = (cfg.clusters.${instance.cluster}.rbac or null) != null;
          message = "etcd ${name}: configure this cluster's RBAC controller on its membership coordinator.";
        })
        coordinators
        ++ lib.mapAttrsToList (name: instance: {
          assertion = instance.peers == {} || cfg.privateNetwork.peers != [];
          message = "etcd ${name}: declare the hosts of its peers in idr.etcd.privateNetwork.peers.";
        })
        instances
        ++ lib.mapAttrsToList (name: instance: let
          hosted = peer:
            lib.any (host: lib.elem peer (host.etcdPeers.${instance.cluster} or [])) cfg.privateNetwork.peers
            || instances ? "${instance.cluster}@${peer}";
          missing = lib.filter (peer: !hosted peer) (lib.attrNames instance.peers);
        in {
          assertion = missing == [];
          message = "etcd ${name}: no host in idr.etcd.privateNetwork.peers lists ${lib.concatStringsSep ", " missing} in etcdPeers.${instance.cluster}, but the member's idr.etcd.peers does. The members cannot reach each other until both use the same name.";
        })
        instances
        ++ lib.mapAttrsToList (name: instance: let
          reaches = client: lib.any (endpoint: endpoint.domain == instance.publicHostname && endpoint.port == instance.publicPort) client.endpoints;
          clients =
            lib.mapAttrsToList (cluster: _: "the RBAC controller of ${cluster}") (lib.filterAttrs (_: cluster: cluster.rbac != null && reaches cluster.rbac) cfg.clusters)
            ++ lib.mapAttrsToList (proxy: _: "proxy ${proxy}") (lib.filterAttrs (_: proxy: proxy.enable && reaches proxy) cfg.proxy);
          # True spellings accepted by Go’s flag parser, including integer 1.
          requiresCertificate = (instance.settings.trusted-ca-file or "") != "" || lib.elem (instance.settings.client-cert-auth or false) [true 1 "1" "t" "T" "TRUE" "true" "True"];
        in {
          assertion = !requiresCertificate || clients == [];
          message = "idr.etcd member ${name}: with trusted-ca-file or client-cert-auth in settings, etcd requires a client certificate, which ${lib.concatStringsSep " and " clients} on this machine cannot present. Remove them from settings.";
        })
        instances;
      idr.network.namespaces =
        lib.genAttrs (map namespace members) (_: {})
        // lib.listToAttrs (map (instance:
          lib.nameValuePair (namespace instance) {links.physical = memberLink instance;})
        linked);

      # A member's certificate is issued again for a changed key of its authority.
      idr.secrets-restarts =
        lib.mapAttrsToList (name: instance: {
          service = tlsUnit name;
          target = instance.ca.caKey.restartTarget;
        })
        issuing;

      systemd.services =
        lib.concatMapAttrs (name: instance: {
          # Active once it has issued, so that a deployment with another
          # authority, or a change of its key, runs it again.
          ${tlsUnit name} = lib.recursiveUpdate (issueUnit name instance) {
            description = "Certificate of etcd member ${name}";
            wantedBy = ["multi-user.target"];
            wants = [instance.ca.caKey.restartTarget];
            after = [instance.ca.caKey.restartTarget];
            unitConfig.StartLimitIntervalSec = 0;
            serviceConfig = {
              RemainAfterExit = true;
              Restart = "on-failure";
              RestartSec = "30s";
            };
          };
          "idr-etcd-tls-renew-${name}" = issueUnit name instance // {description = "Daily certificate of etcd member ${name}";};
          # etcd joins the others and only then misses the file. Promoted
          # meanwhile, it would cost them their quorum.
          ${instance.unit}.serviceConfig.ExecStartPre = ["${lib.getExe' pkgs.coreutils "test"} -r ${tlsState name}/served/cert.pem"];
        })
        issuing;
      systemd.timers = lib.mapAttrs' (name: _:
        lib.nameValuePair "idr-etcd-tls-renew-${name}" {
          description = "Daily certificate of etcd member ${name}";
          wantedBy = ["timers.target"];
          timerConfig = {
            OnCalendar = "daily";
            RandomizedDelaySec = "1h";
          };
        })
      issuing;
      idr.privateGroups =
        lib.mapAttrsToList (name: _: {
          name = tlsGroup name;
          owner = "etcd TLS of ${name}";
        })
        issuing;
      # Members reach their served files below it.
      systemd.tmpfiles.rules = lib.mkIf (issuing != {}) (["d /var/lib/idr-etcd-tls 0755 root root -"] ++ issueLock.files);
    })
    (lib.mkIf raft {
      environment.etc = lib.mapAttrs' (_: instance:
        lib.nameValuePair "idr-etcd/retire-${instance.cluster}" {source = retire instance;})
      controllers;
      idr.secrets-used = lib.attrValues networkSecrets;
      idr.network.wireguardMTU.interfaces.etcd = {
        inherit interface fallbackMTU;
        namespace = "physical";
      };
      idr.connectivity = lib.mkIf (found != []) {
        enable = true;
        allowedPorts = [cfg.privateNetwork.listenPort];
        # WireGuard takes one preshared key for a peer.
        publish = lib.listToAttrs (map (peer:
          lib.nameValuePair (raftGroup (here peer) (there peer)) {
            inherit (peer) psk;
            previousPsk = null;
            ports = [cfg.privateNetwork.listenPort];
          })
        found);
        peers = lib.listToAttrs (map (peer:
          lib.nameValuePair (raftGroup (there peer) (here peer)) {
            inherit (peer) psk;
            previousPsk = null;
            ports = [peer.endpoint.port];
            addresses = lib.optional (fixed peer && literal peer.endpoint.address) peer.endpoint.address;
            # The tunnel has its endpoint, or the peer calls this host.
            optional = true;
            inherit (peer.endpoint) lan workspaceAddress;
            port = peer.endpoint.connectivityPort;
          })
        found);
      };
      idr.network.physical = lib.mkIf physical.enabled {
        netdevs.${interface} = "private";
        extraInputRules = inputRules;
        reservedPorts = [
          {
            proto = "udp";
            port = cfg.privateNetwork.listenPort;
          }
        ];
      };
      idr.network.namespaces.physical.nftables.tables.etcd_peers = {
        family = "ip6";
        content = ''
          chain source {
            type nat hook postrouting priority srcnat - 2; policy accept;
            ${lib.concatMapStringsSep "\n" peerNat (lib.filter (instance: instance.peers != {}) members)}
          }
        '';
      };
      networking.useNetworkd = true;
      networking.nftables.enable = lib.mkIf (!physical.enabled) (lib.mkDefault true);
      networking.firewall = lib.mkIf (!physical.enabled) {
        filterForward = lib.mkDefault true;
        extraInputRules = inputRules;
      };

      # A connection identifies a single peer by its WireGuard source address.
      # Serialize requests so two first starts cannot both propose a learner.
      systemd.sockets =
        lib.mapAttrs' (_: instance: peerSocket (admissionListener instance) {MaxConnections = 1;}) coordinators
        // lib.listToAttrs (map turnSocket turnMembers);
      systemd.network = {
        enable = true;
        netdevs.${interface} = {
          netdevConfig = {
            Kind = "wireguard";
            Name = interface;
            MTUBytes = toString fallbackMTU;
          };
          wireguardConfig = {
            PrivateKey = "@${privateKey}";
            ListenPort = cfg.privateNetwork.listenPort;
          };
          wireguardPeers = lib.imap0 (index: peer:
            {
              PublicKey = peer.pubKey;
              PresharedKey = "@${peerKey index}";
              AllowedIPs = lib.concatLists (lib.mapAttrsToList (cluster: names:
                map (name: "${address cfg.privateNetwork.ipv6Prefix cluster name}/128") names)
              peer.etcdPeers);
            }
            // lib.optionalAttrs (fixed peer) {Endpoint = configuredEndpoint peer;})
          cfg.privateNetwork.peers;
        };
        networks.${interface} = {
          matchConfig.Name = interface;
          address = map (instance: "${instance.address}/48") (lib.attrValues instances);
          networkConfig.LinkLocalAddressing = "no";
          # Co-located clusters must use a source address from the destination's cluster.
          routes = lib.attrValues (lib.listToAttrs (lib.concatMap (instance:
            map (peer:
              lib.nameValuePair peer.address {
                Destination = "${peer.address}/128";
                PreferredSource = instance.address;
              }) (lib.attrValues instance.peers)) (lib.attrValues instances)));
        };
      };

      # New WireGuard keys are applied.
      idr.secrets-restarts =
        map (target: {
          service = "idr-etcd-wg-keys";
          inherit target;
        })
        networkTargets;

      systemd.services =
        {
          ${manager} = {
            wants = networkTargets;
            # networkd starts before sysinit, so restart targets alone do not
            # guarantee that SOPS and generated credentials exist yet.
            after = ["sops-install-secrets.service" "idr-secrets.service"] ++ networkTargets;
            serviceConfig.LoadCredential = networkCredentials;
          };
          # New keys apply to the interface in place. Restarting networkd would
          # renew every peer's session, and it reads the keys again when it
          # restarts for other reasons.
          idr-etcd-wg-keys = physical.service {
            description = "Apply etcd WireGuard keys";
            wantedBy = ["multi-user.target"];
            bindsTo = [deviceUnit];
            wants = networkTargets;
            after = [deviceUnit "${manager}.service"] ++ networkTargets;
            serviceConfig = hardening.network {
              Type = "oneshot";
              RemainAfterExit = true;
              # In the physical namespace there is no systemd device unit.
              # networkd itself can be ready before it creates the interface.
              BindReadOnlyPaths = lib.optional physical.enabled "/run/idr-physical/netif:/run/systemd/netif";
              ExecStartPre =
                lib.mkIf physical.enabled (lib.mkDefault
                  "${config.systemd.package}/lib/systemd/systemd-networkd-wait-online --interface=${interface}:routable --ipv6 --timeout=30");
              LoadCredential = networkCredentials;
              ExecStart = lib.concatStringsSep " " (
                ["${lib.getExe' pkgs.wireguard-tools "wg"} set ${interface} private-key %d/${privateKey}"]
                ++ lib.imap0 (index: peer: "peer ${utils.escapeSystemdExecArg peer.pubKey} preshared-key %d/${peerKey index}") cfg.privateNetwork.peers
              );
              Restart = "on-failure";
              RestartSec = "2s";
              AmbientCapabilities = ["CAP_NET_ADMIN"];
            };
          };
          # Each start of the tunnel brings the configured endpoints back.
          idr-etcd-wg-endpoints = lib.mkIf (found != []) (physical.service {
            description = "Point the etcd members' tunnel at their hosts";
            wantedBy = ["multi-user.target" "idr-etcd-wg-keys.service"];
            partOf = ["idr-etcd-wg-keys.service"];
            after = ["idr-etcd-wg-keys.service"];
            path = [pkgs.wireguard-tools pkgs.conntrack-tools];
            serviceConfig = hardening.network {
              Type = "notify";
              ExecStart = "${lib.getExe (pkgs.callPackage ./admission {})} hosts ${hostSettings}";
              AmbientCapabilities = ["CAP_NET_ADMIN"];
              Restart = "always";
              RestartSec = 2;
            };
          });
        }
        // lib.mapAttrs' (_: instance: let
          unit = "idr-etcd-rbac-${instance.cluster}";
          rbac = cfg.clusters.${instance.cluster}.rbac;
        in
          lib.nameValuePair "${admissionUnit instance}@" ((controller instance.cluster rbac).client {
            description = "Admit a declared etcd peer to ${instance.cluster}";
            after = ["${unit}.service"];
            wants = ["${unit}.service"];
            path = [rbac.package pkgs.coreutils];
            environment =
              lib.filterAttrs (name: _: lib.hasPrefix "ETCDCTL_" name) config.systemd.services.${unit}.environment
              // {XDG_CONFIG_HOME = "/var/empty";};
            serviceConfig = {
              Type = "oneshot";
              DynamicUser = true;
              StandardInput = "socket";
              StandardOutput = "socket";
              StandardError = "journal";
              TimeoutStartSec = "30s";
              LoadCredential = "root-password:${rbac.rootPassword.path}";
              ExecStart = "${admission} serve ${roster instance}";
            };
          }))
        controllers
        // lib.listToAttrs (map (instance: lib.nameValuePair "${(turnListener instance).unit}@" (turn.service pkgs instance)) turnMembers)
        // lib.mapAttrs' (_: instance:
          lib.nameValuePair instance.unit {
            requires = lib.optional (!physical.enabled) deviceUnit;
            wants = lib.optionals physical.enabled [deviceUnit "idr-etcd-wg-keys.service"];
            after = [deviceUnit "network.target"] ++ lib.optional physical.enabled "idr-etcd-wg-keys.service";
          })
        instances;
    })
    (lib.optionalAttrs (options ? idr.telemetry) (lib.mkIf (cfg.enable && hasMembers && (raft || issuing != {})) {
      idr.telemetry.sources.idr-etcd = {
        units =
          lib.optional raft "idr-etcd-wg-keys.service"
          ++ lib.optional (raft && found != []) "idr-etcd-wg-endpoints.service"
          ++ lib.concatMap (unit: ["${unit}.socket" "${unit}@.service"]) (map admissionUnit (lib.attrValues coordinators) ++ map (instance: (turnListener instance).unit) turnMembers)
          ++ lib.concatMap (name: ["${tlsUnit name}.service" "idr-etcd-tls-renew-${name}.service" "idr-etcd-tls-renew-${name}.timer"]) (lib.attrNames issuing);
        # One definition each: members whose names become alike conflict
        # instead of one hiding the other.
        metrics = lib.mkMerge (map (name: {
          "certificate-${builtins.replaceStrings ["@" "."] ["_" "_"] name}" = {
            format = "prometheus";
            file = metricsFile name;
          };
        }) (lib.attrNames issuing));
        alerts.idr-etcd-certificates = lib.mkIf (issuing != {}) {
          rules = lib.mapAttrsRecursive (_: lib.mkDefault) (import ./alerts.nix).certificates;
        };
      };
    }))
  ];
}
