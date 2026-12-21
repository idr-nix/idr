top: {
  config,
  lib,
  options,
  pkgs,
  utils,
  ...
}: let
  inherit (lib) mkOption types;
  physical = config.idr.network.physical.units;
  manager =
    if physical.enabled
    then "idr-physical-networkd"
    else "systemd-networkd";
  member = import ./member.nix {inherit top lib pkgs;};
  inherit (member) render;
  host = import ./host.nix {inherit top lib pkgs;};
  cfg = config.idr.etcd;
  # Existing cluster declarations use the same service and keep their unit names.
  declared = lib.concatMapAttrs (cluster: settings:
    lib.mapAttrs' (name: instance:
      lib.nameValuePair "idr-etcd-${cluster}@${name}" {
        imports = [top.self.modules.service.etcd-host];
        idr.etcd =
          removeAttrs instance ["enable" "address" "peers"]
          // {
            inherit cluster name;
            peers = lib.mapAttrs (_: _: {}) instance.peers;
          };
      }) (lib.filterAttrs (_: instance: instance.enable) settings.instances))
  cfg.clusters;
  members = top.idr-lib.concatMapServices (unit: service:
    lib.optional (service ? idr.etcd.cluster) (service.idr.etcd // {inherit unit;}))
  config.system.services;
  # Deciding whether to enable networkd can precede evaluating services
  # that import their peers from the machine configuration.
  hasMembers = declared != {} || members != [];
  instances = lib.listToAttrs (map (instance: lib.nameValuePair "${instance.cluster}@${instance.name}" instance) members);
  namespace = instance: "etcd-${instance.cluster}@${instance.name}";
  network = {
    options,
    config,
    ...
  }: {
    options.services = services;
    config = lib.optionalAttrs (options ? idr.etcd.ipv6Prefix) {
      idr.network.join = lib.mkIf cfg.enable (namespace config.idr.etcd);
      idr.etcd.ipv6Prefix = cfg.privateNetwork.ipv6Prefix;
      systemd.service.enable = lib.mkIf (!cfg.enable) false;
    };
  };
  services = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submoduleWith {
      class = "service";
      modules = [network];
    });
  };
  interface = "idr-etcd-wg";
  fallbackMTU = 1420;
  inherit (host) peerPort membershipPort tlsGroup tlsState tlsUnit;
  coordinates = instance: instance.membershipCoordinator == instance.name && instance.initialClusterState == "existing";
  coordinators = lib.filterAttrs (_: instance: coordinates instance) instances;
  admissionListener = instance: "[${instance.address}]:${toString membershipPort}";
  # NixOS leaves active sockets bound to their old address on a switch.
  admissionUnit = instance: let
    binding = builtins.toJSON [physical.enabled (admissionListener instance)];
  in "idr-etcd-admit-${instance.cluster}-${top.idr-lib.shortHash 16 binding}";
  admission = pkgs.writers.writeNu "idr-etcd-admit" (builtins.readFile ./membership.nu);
  deviceUnit =
    if physical.enabled
    then "${manager}.service"
    else "sys-subsystem-net-devices-${utils.escapeSystemdPath interface}.device";
  networkSecrets =
    {idr-etcd-private-key = cfg.privateNetwork.privKey;}
    // lib.listToAttrs (lib.imap0 (index: peer:
      lib.nameValuePair "idr-etcd-peer-${toString index}" peer.psk)
    cfg.privateNetwork.peers);
  networkTargets = lib.unique (map (secret: secret.restartTarget) (lib.attrValues networkSecrets));
  # A member with a certificate authority issues its own certificate, as root,
  # into a directory whose served files etcd's group reads.
  issuing = lib.filterAttrs (_: instance: instance.ca != null) instances;
  collecting = config.idr.telemetry.collecting or false;
  # Kept over a reboot with the certificate that the member serves, so that its
  # expiry is still read while issuing fails.
  metricsFile = name: "${tlsState name}.prom";
  issueCertificate = pkgs.writers.writeNu "idr-etcd-issue-certificate" (builtins.readFile ./issue-certificate.nu);
  # One run at a time: at a start or a changed authority, and each day.
  issue = name: instance:
    utils.escapeSystemdExecArgs [
      (lib.getExe' pkgs.util-linux "flock")
      "/run/idr-etcd-tls-${name}.lock"
      issueCertificate
      (tlsState name)
      "${instance.ca.caCert}"
      (toString instance.ca.caKey.path)
      (tlsGroup name)
      (toString instance.crossCertificates)
      (toString instance.certDays)
      (lib.optionalString collecting (metricsFile name))
      instance.publicHostname
    ];
  issueUnit = name: instance: {
    path = [pkgs.openssl pkgs.coreutils];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = issue name instance;
    };
  };
  memberLink = instance: let
    peers = lib.mapAttrsToList (_: peer: peer.address) instance.peers;
    client = {
      proto = "tcp";
      port = instance.publicPort;
    };
    loopback = "[::1]:${toString instance.publicPort}";
    localHosts = lib.attrNames (lib.filterAttrs (ip: names:
      ip != "::1" && lib.elem instance.publicHostname names)
    config.networking.hosts);
  in {
    ipv4.enable = true;
    inbound.client = client // {localAddresses = lib.unique (["127.0.0.1"] ++ localHosts);};
    proxies.client = {
      listenOnPeer = true;
      listen = loopback;
      target = loopback;
    };
    publish = {
      client = lib.mkIf (instance.allowedIPs != []) (client // {sources = instance.allowedIPs;});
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
    };
  };
  # A shared WireGuard interface can have several source addresses. The
  # remote coordinator must see the address belonging to this member.
  peerNat = instance: let
    local = config.idr.network.addresses.${namespace instance}.ipv6;
  in ''oifname "${interface}" ip6 saddr ${local} snat to ${instance.address}'';
  rules =
    (map (peer: {
        source = peer.endpoint.address;
        protocol = "udp";
        port = cfg.privateNetwork.listenPort;
      })
      cfg.privateNetwork.peers)
    ++ lib.concatMap (instance:
      map (peer: {
        source = peer.address;
        destination = instance.address;
        inherit interface;
        port = membershipPort;
        protocol = "tcp";
      }) (lib.attrValues instance.peers))
    (lib.attrValues coordinators);
  inputRules = lib.concatMapStringsSep "\n" (rule: let
    family =
      if lib.hasInfix ":" rule.source
      then "ip6"
      else "ip";
  in
    lib.optionalString (rule ? interface) ''iifname "${rule.interface}" ''
    + "${family} saddr ${rule.source} "
    + lib.optionalString (rule ? destination) "${family} daddr ${rule.destination} "
    + "${rule.protocol} dport ${toString rule.port} accept")
  rules;
in {
  options.system.services = services;
  options.idr.etcd.enable = mkOption {
    type = types.bool;
    default =
      hasMembers
      || lib.any (cluster: cluster.rbac != null) (lib.attrValues cfg.clusters)
      || lib.any (proxy: proxy.enable) (lib.attrValues cfg.proxy);
    defaultText = "Enabled when instances, proxies, or RBAC are configured.";
    description = "Whether to enable the configured etcd services.";
  };
  config = lib.mkMerge [
    {
      system.services = lib.optionalAttrs (declared != {} && cfg.enable) declared;
      assertions = [
        {
          assertion = lib.length members == lib.length (lib.attrNames instances);
          message = "etcd members on a machine must have distinct cluster and member name pairs.";
        }
      ];
    }
    (lib.mkIf (cfg.enable && hasMembers) {
      idr.secrets-used = lib.attrValues networkSecrets;
      idr.network.wireguardMTU.interfaces.etcd = lib.mkIf (cfg.privateNetwork.peers != []) {
        inherit interface fallbackMTU;
        namespace = "physical";
      };
      assertions =
        lib.mapAttrsToList (name: instance: {
          assertion = (cfg.clusters.${instance.cluster}.rbac or null) != null;
          message = "etcd ${name}: configure this cluster's RBAC controller on its membership coordinator.";
        })
        coordinators
        ++ lib.mapAttrsToList (name: instance: let
          reaches = client: lib.any (endpoint: endpoint.domain == instance.publicHostname && endpoint.port == instance.publicPort) client.endpoints;
          clients =
            lib.mapAttrsToList (cluster: _: "the RBAC controller of ${cluster}") (lib.filterAttrs (_: cluster: cluster.rbac != null && reaches cluster.rbac) cfg.clusters)
            ++ lib.mapAttrsToList (proxy: _: "proxy ${proxy}") (lib.filterAttrs (_: proxy: proxy.enable && reaches proxy) cfg.proxy);
          # True spellings accepted by Go’s flag parser, including integer 1.
          clientAuth = render (instance.settings.client-cert-auth or false);
          requiresCertificate = (instance.settings.trusted-ca-file or "") != "" || lib.elem clientAuth ["1" "t" "T" "TRUE" "true" "True"];
        in {
          assertion = !requiresCertificate || clients == [];
          message = "idr.etcd member ${name}: with trusted-ca-file or client-cert-auth in settings, etcd requires a client certificate, which ${lib.concatStringsSep " and " clients} on this machine cannot present. Remove them from settings.";
        })
        instances;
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
      idr.network.namespaces =
        lib.listToAttrs (map (instance:
          lib.nameValuePair (namespace instance) {
            links.physical = memberLink instance;
          })
        members)
        // {
          physical.nftables.tables.etcd_peers = {
            family = "ip6";
            content = ''
              chain source {
                type nat hook postrouting priority srcnat - 2; policy accept;
                ${lib.concatMapStringsSep "\n" peerNat members}
              }
            '';
          };
        };
      networking.useNetworkd = true;
      networking.nftables.enable = lib.mkIf (!physical.enabled) (lib.mkDefault true);
      networking.firewall = lib.mkIf (!physical.enabled) {
        filterForward = lib.mkDefault true;
        extraInputRules = inputRules;
      };

      # A connection identifies a single peer by its WireGuard source address.
      # Serialize requests so two first starts cannot both propose a learner.
      systemd.sockets = lib.mapAttrs' (_: instance:
        lib.nameValuePair (admissionUnit instance) (physical.socket {
          wantedBy = ["sockets.target"];
          listenStreams = [(admissionListener instance)];
          socketConfig = {
            FreeBind = true;
            Accept = true;
            MaxConnections = 1;
          };
        }))
      coordinators;
      systemd.network = {
        enable = true;
        netdevs.${interface} = {
          netdevConfig = {
            Kind = "wireguard";
            Name = interface;
            MTUBytes = toString fallbackMTU;
          };
          wireguardConfig = {
            PrivateKey = "@idr-etcd-private-key";
            ListenPort = cfg.privateNetwork.listenPort;
          };
          wireguardPeers =
            lib.imap0 (index: peer: {
              PublicKey = peer.pubKey;
              PresharedKey = "@idr-etcd-peer-${toString index}";
              AllowedIPs = lib.concatLists (lib.mapAttrsToList (cluster: names:
                map (name: "${top.idr-lib.mkIPv6 cfg.privateNetwork.ipv6Prefix (builtins.toJSON [cluster name])}/128") names)
              peer.etcdPeers);
              Endpoint = "${top.idr-lib.normalizeHost peer.endpoint.address}:${toString peer.endpoint.port}";
            })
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

      # systemd orders a bind after the mounts covering its source. Native
      # ZFS datasets have no mount unit for it to discover.
      systemd.mounts =
        map (instance: {
          what = lib.replaceStrings ["%"] ["%%"] (toString instance.dataDir);
          where = "/var/lib/private/${instance.unit}";
          type = "none";
          options = "bind";
          after = lib.optional (config.boot.zfs.enabled && !config.boot.isContainer) "zfs-mount.service";
        })
        members;

      # New WireGuard keys are applied, and a member's certificate is issued
      # again for a changed key of its authority.
      idr.secrets-restarts =
        map (target: {
          service = "idr-etcd-wg-keys";
          inherit target;
        })
        networkTargets
        ++ lib.mapAttrsToList (name: instance: {
          service = tlsUnit name;
          target = instance.ca.caKey.restartTarget;
        })
        issuing;

      systemd.services =
        {
          ${manager} = {
            wants = networkTargets;
            # networkd starts before sysinit, so restart targets alone do not
            # guarantee that SOPS and generated credentials exist yet.
            after = ["sops-install-secrets.service" "idr-secrets.service"] ++ networkTargets;
            serviceConfig.LoadCredential = lib.mapAttrsToList (name: secret: "${name}:${secret.path}") networkSecrets;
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
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              # In the physical namespace there is no systemd device unit.
              # networkd itself can be ready before it creates the interface.
              BindReadOnlyPaths = lib.optional physical.enabled "/run/idr-physical/netif:/run/systemd/netif";
              ExecStartPre =
                lib.mkIf physical.enabled (lib.mkDefault
                  "${config.systemd.package}/lib/systemd/systemd-networkd-wait-online --interface=${interface}:routable --ipv6 --timeout=30");
              ExecStart = utils.escapeSystemdExecArgs (
                [(lib.getExe' pkgs.wireguard-tools "wg") "set" interface "private-key" (toString cfg.privateNetwork.privKey.path)]
                ++ lib.concatMap (peer: ["peer" peer.pubKey "preshared-key" (toString peer.psk.path)]) cfg.privateNetwork.peers
              );
              Restart = "on-failure";
              RestartSec = "2s";
              CapabilityBoundingSet = ["CAP_NET_ADMIN"];
            };
          };
        }
        // lib.mapAttrs' (_: instance: let
          controller = "idr-etcd-rbac-${instance.cluster}";
          rbac = cfg.clusters.${instance.cluster}.rbac;
          peerURL = peer: "http://${top.idr-lib.normalizeHost peer.address}:${toString peerPort}";
          peers = pkgs.writers.writeJSON "etcd-${instance.cluster}-peers.json" {
            inherit (instance) name;
            url = peerURL instance;
            peers = lib.mapAttrs (_: peer: peerURL peer) instance.peers;
          };
        in
          lib.nameValuePair "${admissionUnit instance}@" (physical.client {
            description = "Admit a declared etcd peer to ${instance.cluster}";
            after = ["${controller}.service"];
            wants = ["${controller}.service"];
            path = [rbac.package pkgs.coreutils];
            environment =
              lib.filterAttrs (name: _: lib.hasPrefix "ETCDCTL_" name) config.systemd.services.${controller}.environment
              // {XDG_CONFIG_HOME = "/var/empty";};
            serviceConfig = {
              Type = "oneshot";
              DynamicUser = true;
              StandardInput = "socket";
              StandardOutput = "socket";
              StandardError = "journal";
              TimeoutStartSec = "30s";
              LoadCredential = "root-password:${rbac.rootPassword.path}";
              ExecStart = "${admission} serve ${peers}";
            };
          })) (lib.filterAttrs (_: instance: (cfg.clusters.${instance.cluster}.rbac or null) != null) coordinators)
        // lib.mapAttrs' (_: instance:
          lib.nameValuePair instance.unit {
            requires = lib.optional (!physical.enabled) deviceUnit;
            wants = lib.optionals physical.enabled [deviceUnit "idr-etcd-wg-keys.service"];
            after = [deviceUnit "network.target"] ++ lib.optional physical.enabled "idr-etcd-wg-keys.service";
          })
        instances
        // lib.concatMapAttrs (name: instance: {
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
      systemd.tmpfiles.rules = lib.mkIf (issuing != {}) ["d /var/lib/idr-etcd-tls 0755 root root -"];
    })
    (lib.optionalAttrs (options ? idr.telemetry) (lib.mkIf (cfg.enable && hasMembers) {
      idr.telemetry.sources.idr-etcd = {
        units =
          ["idr-etcd-wg-keys.service"]
          ++ lib.concatMap (instance: ["${admissionUnit instance}.socket" "${admissionUnit instance}@.service"]) (lib.attrValues coordinators)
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
