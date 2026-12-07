top: {
  config,
  lib,
  pkgs,
  utils,
  ...
}: let
  physical = import ../preset/network/units.nix {inherit config lib;};
  manager =
    if physical.enabled
    then "idr-physical-networkd"
    else "systemd-networkd";
  cfg = config.idr.etcd;
  instances = lib.listToAttrs (lib.concatLists (lib.mapAttrsToList (clusterName: cluster:
    lib.mapAttrsToList (name: instance:
      lib.nameValuePair "${clusterName}@${name}" (instance // {inherit name;}))
    (lib.filterAttrs (_: instance: instance.enable) cluster.instances))
  cfg.clusters));
  interface = "idr-etcd-wg";
  # Only privileged processes may bind it, so no local process can take over a
  # member's peer traffic while the member is down.
  peerPort = 1023;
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
  # A group of its own for each member: others on the machine read no key of it.
  tlsGroup = name: "idr-etcd-tls-${top.idr-lib.shortHash 12 name}";
  tlsUnit = name: "idr-etcd-tls-issue-${name}";
  tlsState = name: "/var/lib/idr-etcd-tls/${name}";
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
      (
        if cfg.metrics.textfileDirectory != null
        then "${cfg.metrics.textfileDirectory}/idr-etcd-tls-${name}.prom"
        else ""
      )
      instance.publicHostname
    ];
  issueUnit = name: instance: {
    path = [pkgs.openssl pkgs.coreutils];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = issue name instance;
    };
  };
  rules =
    (map (peer: {
        source = peer.endpoint.address;
        protocol = "udp";
        port = cfg.privateNetwork.listenPort;
      })
      cfg.privateNetwork.peers)
    ++ lib.concatMap (instance:
      (map (source: {
          inherit source;
          protocol = "tcp";
          port = instance.publicPort;
        })
        instance.allowedIPs)
      ++ map (peer: {
        source = peer.address;
        destination = instance.address;
        inherit interface;
        protocol = "tcp";
        port = peerPort;
      }) (lib.attrValues instance.peers))
    (lib.attrValues instances);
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
  config = lib.mkIf (cfg.enable && instances != {}) {
    idr.secrets-used =
      lib.attrValues networkSecrets
      ++ lib.concatMap (instance: lib.filter (secret: secret != null) [instance.cert instance.certKey (instance.ca.caKey or null)]) (lib.attrValues instances);
    idr.network.physical = lib.mkIf physical.enabled {
      netdevs.${interface} = "private";
      extraInputRules = inputRules;
      reservedPorts =
        [
          {
            proto = "udp";
            port = cfg.privateNetwork.listenPort;
          }
        ]
        ++ map (instance: {
          proto = "tcp";
          port = instance.publicPort;
        }) (lib.attrValues instances);
    };
    networking.useNetworkd = true;
    networking.firewall = {
      extraInputRules = lib.mkIf (!physical.enabled && config.networking.nftables.enable) inputRules;
      extraCommands = lib.mkIf (!physical.enabled && !config.networking.nftables.enable) (lib.concatMapStringsSep "\n" (rule:
        lib.escapeShellArgs ([
            (
              if lib.hasInfix ":" rule.source
              then "ip6tables"
              else "iptables"
            )
            "-A"
            "nixos-fw"
            "-s"
            rule.source
            "-p"
            rule.protocol
            "--dport"
            (toString rule.port)
          ]
          ++ lib.optionals (rule ? interface) ["-i" rule.interface]
          ++ lib.optionals (rule ? destination) ["-d" rule.destination]
          ++ ["-j" "nixos-fw-accept"]))
      rules);
    };

    systemd.network = {
      enable = true;
      netdevs.${interface} = {
        netdevConfig = {
          Kind = "wireguard";
          Name = interface;
          MTUBytes = "1420";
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

    fileSystems = lib.mapAttrs' (name: instance:
      lib.nameValuePair "/var/lib/private/idr-etcd-${name}" {
        device = instance.dataDir;
        fsType = "none";
        options = ["bind"];
      })
    instances;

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
      // lib.mapAttrs' (name: instance: let
        unitName = "idr-etcd-${name}";
        # Only to start after the certificate exists: etcd reads the files again
        # at each TLS handshake, so a renewal needs no restart.
        targets =
          if instance.ca != null
          # With an authority, the member's certificate is issued first.
          then ["${tlsUnit name}.service"]
          else lib.unique [instance.cert.restartTarget instance.certKey.restartTarget];
        peerURL = address: "http://${top.idr-lib.normalizeHost address}:${toString peerPort}";
      in
        lib.nameValuePair unitName (physical.client {
          description = "etcd member ${name}";
          wantedBy = ["multi-user.target"];
          requires = lib.optional (!physical.enabled) deviceUnit;
          wants = targets ++ lib.optional physical.enabled deviceUnit;
          after = [deviceUnit "network.target"] ++ targets;
          environment = {
            ETCD_NAME = instance.name;
            ETCD_DATA_DIR = "/var/lib/${unitName}";
            ETCD_FEATURE_GATES = "InitialCorruptCheck=true";
            ETCD_AUTO_COMPACTION_MODE = "periodic";
            ETCD_AUTO_COMPACTION_RETENTION = instance.autoCompactionRetention;
            ETCD_QUOTA_BACKEND_BYTES = toString instance.quotaBackendBytes;
            ETCD_WATCH_PROGRESS_NOTIFY_INTERVAL = "5s";
            ETCD_CERT_FILE =
              if instance.ca != null
              then "${tlsState name}/served/cert.pem"
              else toString instance.cert.path;
            ETCD_KEY_FILE =
              if instance.ca != null
              then "${tlsState name}/served/key.pem"
              else toString instance.certKey.path;
            ETCD_INITIAL_CLUSTER_TOKEN = instance.clusterToken;
            ETCD_INITIAL_CLUSTER_STATE = instance.initialClusterState;
            ETCD_INITIAL_CLUSTER = lib.concatStringsSep "," (
              ["${instance.name}=${peerURL instance.address}"]
              ++ lib.mapAttrsToList (name: peer: "${name}=${peerURL peer.address}") instance.peers
            );
            ETCD_INITIAL_ADVERTISE_PEER_URLS = peerURL instance.address;
            ETCD_LISTEN_PEER_URLS = peerURL instance.address;
            ETCD_LISTEN_CLIENT_URLS = "https://[::]:${toString instance.publicPort}";
            ETCD_ADVERTISE_CLIENT_URLS = "https://${top.idr-lib.normalizeHost instance.publicHostname}:${toString instance.publicPort}";
          };
          serviceConfig = {
            Type = "notify";
            ExecStart = "${instance.package}/bin/etcd";
            Restart = "on-failure";
            RestartSec = "5s";
            TimeoutStartSec = "300s";
            LimitNOFILE = lib.mkDefault 40000;
            DynamicUser = true;
            AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
            CapabilityBoundingSet = ["CAP_NET_BIND_SERVICE"];
            StateDirectory = unitName;
            StateDirectoryMode = "0700";
            SupplementaryGroups =
              if instance.ca != null
              then [(tlsGroup name)]
              else lib.unique [instance.cert.group instance.certKey.group];
            IOSchedulingClass = "best-effort";
            IOSchedulingPriority = 2;
          };
        }))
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
    users.groups = lib.mapAttrs' (name: _: lib.nameValuePair (tlsGroup name) {}) issuing;
    # Members reach their served files below it.
    systemd.tmpfiles.rules = lib.mkIf (issuing != {}) ["d /var/lib/idr-etcd-tls 0755 root root -"];
  };
}
