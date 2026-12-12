top: {
  config,
  lib,
  options,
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
  peerURL = address: "http://${top.idr-lib.normalizeHost address}:${toString peerPort}";
  # etcd's options that the module sets for a member, from its own options.
  owned = name: instance: {
    inherit (instance) name;
    data-dir = "/var/lib/idr-etcd-${name}";
    auto-compaction-retention = instance.autoCompactionRetention;
    quota-backend-bytes = toString instance.quotaBackendBytes;
    cert-file =
      if instance.ca != null
      then "${tlsState name}/served/cert.pem"
      else toString instance.cert.path;
    key-file =
      if instance.ca != null
      then "${tlsState name}/served/key.pem"
      else toString instance.certKey.path;
    initial-cluster-token = instance.clusterToken;
    initial-cluster-state = instance.initialClusterState;
    initial-cluster = lib.concatStringsSep "," (
      ["${instance.name}=${peerURL instance.address}"]
      ++ lib.mapAttrsToList (name: peer: "${name}=${peerURL peer.address}") instance.peers
    );
    initial-advertise-peer-urls = peerURL instance.address;
    listen-peer-urls = peerURL instance.address;
    listen-client-urls = "https://[::]:${toString instance.publicPort}";
    advertise-client-urls = "https://${top.idr-lib.normalizeHost instance.publicHostname}:${toString instance.publicPort}";
  };
  settingSecrets = instance: lib.filter top.idr-lib.isSecret (lib.attrValues instance.settings);
  # toString would write false as the empty string, which etcd reads as unset.
  render = value:
    if top.idr-lib.isSecret value
    then toString value.path
    else lib.generators.mkValueStringDefault {} value;
  # A member with a certificate authority issues its own certificate, as root,
  # into a directory whose served files etcd's group reads.
  issuing = lib.filterAttrs (_: instance: instance.ca != null) instances;
  # A group of its own for each member: others on the machine read no key of it.
  tlsGroup = name: "idr-etcd-tls-${top.idr-lib.shortHash 12 name}";
  tlsUnit = name: "idr-etcd-tls-issue-${name}";
  tlsState = name: "/var/lib/idr-etcd-tls/${name}";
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
  config = lib.mkMerge [
    (lib.mkIf (cfg.enable && instances != {}) {
      idr.secrets-used =
        lib.attrValues networkSecrets
        ++ lib.concatMap (instance: lib.filter (secret: secret != null) [instance.cert instance.certKey (instance.ca.caKey or null)] ++ settingSecrets instance) (lib.attrValues instances);
      assertions =
        lib.mapAttrsToList (name: instance: let
          # config-file makes etcd ignore its environment, and the others
          # replace the cluster that the module declares.
          refused = lib.filter (key: builtins.match "[a-z][a-z0-9-]*" key == null || owned name instance ? ${key} || lib.elem key ["config-file" "force-new-cluster" "discovery"] || lib.hasPrefix "discovery-" key) (lib.attrNames instance.settings);
        in {
          assertion = refused == [];
          message = "idr.etcd member ${name}: settings takes etcd's option names, without those that the module or its own options set, or that would override them: ${lib.concatStringsSep ", " refused}.";
        })
        instances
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
      # etcd only warns about an option in its environment that it does not
      # know, so the build parses the settings as arguments. A build for
      # another platform cannot run etcd.
      system.checks = lib.optionals (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) (lib.mapAttrsToList (_: instance:
        pkgs.runCommand "idr-etcd-settings" {} "${lib.escapeShellArgs (["${instance.package}/bin/etcd"] ++ lib.mapAttrsToList (key: value: "--${key}=${render value}") instance.settings ++ ["--version"])} > $out")
      (lib.filterAttrs (_: instance: instance.settings != {}) instances));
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
        issuing
        # etcd opens the files of its settings when it starts.
        ++ lib.concatLists (lib.mapAttrsToList (name: instance:
          map (secret: {
            target = secret.restartTarget;
            service = "idr-etcd-${name}";
          }) (settingSecrets instance))
        instances);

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
          settingTargets = lib.unique (map (secret: secret.restartTarget) (settingSecrets instance));
        in
          lib.nameValuePair unitName (physical.client {
            description = "etcd member ${name}";
            wantedBy = ["multi-user.target"];
            requires = lib.optional (!physical.enabled) deviceUnit;
            wants = targets ++ settingTargets ++ lib.optional physical.enabled deviceUnit;
            after = [deviceUnit "network.target"] ++ targets ++ settingTargets;
            environment = lib.mapAttrs' (key: lib.nameValuePair "ETCD_${lib.toUpper (lib.replaceStrings ["-"] ["_"] key)}") (
              {
                feature-gates = "InitialCorruptCheck=true";
                auto-compaction-mode = "periodic";
                watch-progress-notify-interval = "5s";
              }
              // lib.mapAttrs (_: render) instance.settings
              // owned name instance
            );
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
              SupplementaryGroups = lib.unique ((
                  if instance.ca != null
                  then [(tlsGroup name)]
                  else [instance.cert.group instance.certKey.group]
                )
                ++ map (secret: secret.group) (settingSecrets instance));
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
    })
    (lib.optionalAttrs (options ? idr.telemetry) (lib.mkIf (cfg.enable && instances != {}) {
      idr.telemetry.sources.idr-etcd = {
        units =
          ["idr-etcd-wg-keys.service"]
          ++ lib.mapAttrsToList (name: _: "idr-etcd-${name}.service") instances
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
