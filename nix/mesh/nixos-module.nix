top: {
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.mesh;
  port = types.ints.between 1 65535;
  ipv6Prefix = types.strMatching "fd[0-9a-f]{2}(:[0-9a-f]{4}){2}";
  inherit (import ./paths.nix {inherit lib;}) identity shared nameFile;
  value = name: service: declaration: "${shared name service}/values/${service.id}/${declaration}.json";
  # The instance's declarations, which the workload sees as
  # /run/idr-mesh/declarations.
  given = name: "/run/idr-mesh-declarations/${name}";
  meshPackage = pkgs.callPackage ./. {};
  meshExe = lib.getExe meshPackage;
  # A package-only switch must not tear down resources held by active oneshots.
  setupTarget = "idr-mesh/bin/idr-mesh";
  setupExe = "/etc/${setupTarget}";
  # Reloads a link: its step file goes first and comes back once the link
  # works. A reload that fails restarts the link, which then repeats until it
  # works, as after any failure of its start.
  reloadStep = pkgs.writers.writeNu "idr-mesh-reload-step" ''
    def --wrapped main [unit: string, file: string, ...command: string] {
      ^${lib.getExe' pkgs.coreutils "rm"} --force $file
      try {
        run-external ($command | first) ...($command | skip 1)
        ^${lib.getExe' pkgs.coreutils "install"} -D --mode=0644 /dev/null $file
      } catch {
        ^${lib.getExe' config.systemd.package "systemctl"} --no-block restart $unit
        exit 1
      }
    }
  '';
  # The agent reads a cluster's password at each login, so a new password
  # needs no restart.
  passwords = lib.mapAttrs (_: settings: settings.password) cfg.etcd;
  meshEtcd = {
    groups = lib.unique (lib.mapAttrsToList (_: password: password.group) passwords);
    # Only to start after the passwords exist.
    targets = lib.unique (lib.mapAttrsToList (_: password: password.restartTarget) passwords);
    clusters = pkgs.writeText "idr-mesh-etcd.json" (builtins.toJSON (lib.mapAttrsToList (cluster: settings: {
        inherit (settings) ipv6Prefix leaseTTLSeconds endpoint username;
        passwordFile = toString passwords.${cluster}.path;
      })
      cfg.etcd));
  };
  # Modular services can own subservices. Use their systemd unit names as
  # inventory keys, including when a subservice has the empty name.
  collect = select: name: service:
    select name service
    // lib.concatMapAttrs (child: collect select (top.idr-lib.serviceUnitName name child)) service.services;
  collectAll = select: lib.concatMapAttrs (collect select) config.system.services;
  network = import ./network.nix {inherit lib config collectAll declaredServices;};
  declaredServices = collectAll (name: service:
    lib.optionalAttrs ((service.idr or {}) ? mesh) {
      ${name} = {
        dataDir = service.idr.dataDirs.default.path or null;
        stateDirectory = service.idr.stateDirectories.default or null;
        inherit (service.idr.mesh) id instanceName initialInstance restartOnAddressChange restartUnitsOnAddressChange etcd peers publish internet onResolversChange firewall nftables shared reloadOnShared ipv4Placeholder units weight leases tls declarations healthChecks healthChecked rolling;
        singleton = service.idr.mesh.singleton or {enable = false;};
      };
    });
  prefixOf = cluster:
    if cluster != null && cfg.etcd ? ${cluster}
    then cfg.etcd.${cluster}.ipv6Prefix
    else null;
  clusterOf = service:
    if service.etcd != null
    then service.etcd
    else cfg.defaultEtcd;
  # The service of this machine with an ID in a cluster, if it is the only one.
  localService = id: cluster: let
    found = lib.attrNames (lib.filterAttrs (_: service: service.id == id && clusterOf service == cluster) declaredServices);
  in
    if lib.length found == 1
    then lib.head found
    else null;
  # Gives each mesh service, sub-services too, its cluster and the cluster's
  # prefix.
  prefixModule = {
    config,
    options,
    ...
  }: {
    options.idr.network = network.option;
    options.services = mkOption {
      type = types.attrsOf (types.submoduleWith {
        class = "service";
        modules = [prefixModule];
      });
    };
    config = lib.optionalAttrs (options ? idr.mesh.ipv6Prefix) {
      idr.mesh.cluster = clusterOf config.idr.mesh;
      idr.mesh.ipv6Prefix = prefixOf (clusterOf config.idr.mesh);
    };
  };
  # Peers in the service's own cluster are reached over WireGuard, `peers`
  # here, and those in other clusters or declared with `link` over links on
  # this machine, `links`.
  meshServices = lib.mapAttrs (name: declared: let
    cluster = clusterOf declared;
    joined = network.joined.${name} or {};
    networkUnits = [name] ++ map (unit: "${name}-${unit}") declared.units ++ lib.attrNames joined;
    peerCluster = peer:
      if peer.etcd != null
      then peer.etcd
      else cluster;
    linked = peer: peer.link || peerCluster peer != cluster;
    peers = lib.filterAttrs (_: peer: !(linked peer)) declared.peers;
    links = lib.mapAttrs (id: peer: {
      cluster = peerCluster peer;
      workload = localService id (peerCluster peer);
      inherit (peer) names routes trust shared inbound psk;
      # Of the routes, this service forwards its own peers for the linked
      # workload, and reaches the others through it.
      forwards = lib.filter (route: peers ? ${route}) peer.routes;
      reaches = lib.filter (route: !(peers ? ${route})) peer.routes;
    }) (lib.filterAttrs (_: linked) declared.peers);
    psks = lib.mapAttrs (_: peer: peer.psk) (lib.filterAttrs (_: peer: peer.psk != null) peers);
  in
    declared
    // {
      inherit cluster peers links joined networkUnits;
      nameFile =
        if !lib.isAttrs declared.instanceName
        then null
        else nameFile name declared.instanceName declared.dataDir;
      singleton =
        declared.singleton
        // {
          units = lib.unique (networkUnits ++ (declared.singleton.units or []));
        };
      ipv6Prefix = prefixOf cluster;
      settingsFile = pkgs.writeText "idr-mesh-settings.json" (builtins.toJSON {
        inherit (declared) id;
        ipv6Prefix = prefixOf cluster;
        peers =
          lib.mapAttrs (peer: psk: {
            psk = toString psk.path;
            inherit (peers.${peer}) names;
          })
          psks;
        links =
          lib.mapAttrs (_: link: {
            ipv6Prefix = prefixOf link.cluster;
            inherit (link) names workload forwards;
          })
          links;
      });
      pskTargets = lib.unique (lib.mapAttrsToList (_: psk: psk.restartTarget) psks);
    })
  declaredServices;
in {
  key = toString ./nixos-module.nix;

  imports = with lib.modules; [
    ../preset/network/physical.nix
    network.module
    (importApply ./singleton.nix {inherit setupExe meshServices;})
    (importApply ./health.nix {inherit meshExe;})
    (importApply ./netd.nix {inherit meshExe;})
    (importApply ./netns.nix {inherit setupExe meshServices;})
    (importApply ./dns.nix {inherit setupExe reloadStep meshServices;})
    (importApply ./publish.nix {inherit setupExe reloadStep meshServices;})
    (importApply ./firewall.nix {inherit setupExe meshServices;})
    (importApply ./link.nix {inherit setupExe meshServices;})
    (importApply ./shared.nix {
      inherit setupExe meshServices;
      directory = shared;
    })
    (importApply ./tls.nix {inherit meshServices identity shared;})
    (importApply ./declarations.nix {inherit meshServices identity shared value given;})
    (importApply ./agent.nix {inherit meshExe meshEtcd;})
    (importApply ./psk.nix {inherit meshExe meshServices;})
    (importApply ./telemetry.nix {inherit meshExe meshServices;})
    (importApply ./rolling.nix {inherit setupExe meshServices meshEtcd;})
  ];

  options.system.services = mkOption {
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [prefixModule];
    });
  };

  options.idr.mesh = {
    enable = lib.mkEnableOption "the service WireGuard mesh";

    dns.ipv6Prefix = mkOption {
      type = ipv6Prefix;
      default = "fd63:51c5:a6f0";
      description = "Local IPv6 /48 prefix for isolated mesh DNS links, as three full lowercase hexadecimal groups.";
    };

    internet.nameservers = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = config.networking.nameservers;
      defaultText = lib.literalExpression "config.networking.nameservers";
      description = "DNS resolvers on the internet that workloads with internet access use for names outside the mesh; the first two count.";
    };

    published = {
      ipv6Prefix = mkOption {
        type = ipv6Prefix;
        default = "fd2e:9c41:57b3";
        description = "Local IPv6 /48 prefix for the links that carry published ports, as three full lowercase hexadecimal groups.";
      };
      ipv4Prefix = mkOption {
        type = types.strMatching "(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\\.(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])";
        default = "10.201";
        example = "172.30";
        description = "Local IPv4 /16 prefix for the links that carry published ports, as its first two octets.";
      };
    };

    publicAddresses = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      example = ["2001:db8::10" "203.0.113.10"];
      description = "Advertise the first 129 distinct WireGuard endpoint addresses in the supplied order. An empty list discovers publicly routable addresses on active interfaces, with IPv6 first.";
    };

    portRange = {
      from = mkOption {
        type = port;
        default = 30000;
        description = "First port of the mesh UDP range, reserved for health checks. WireGuard instances use the remaining ports.";
      };
      to = mkOption {
        type = port;
        default = 32767;
        description = "Last UDP port available for local mesh instances, inclusive.";
      };
    };

    defaultEtcd = mkOption {
      type = types.nullOr types.str;
      default =
        if lib.length (lib.attrNames cfg.etcd) == 1
        then lib.head (lib.attrNames cfg.etcd)
        else null;
      defaultText = lib.literalMD "the only cluster in `idr.mesh.etcd`, if there is one";
      example = "main";
      description = "The `idr.mesh.etcd` cluster that services register in unless they choose another.";
    };

    etcd = mkOption {
      type = types.attrsOf (types.submodule ({
        name,
        config,
        ...
      }: {
        options = {
          ipv6Prefix = mkOption {
            type = ipv6Prefix;
            example = "fd5a:1c3e:9b27";
            description = "IPv6 /48 prefix of the mesh in this cluster, as three full lowercase hexadecimal groups: `fd` and ten random hexadecimal digits (RFC 4193), so that no two meshes share one. Use the same value on all machines, and a different one for each cluster.";
          };
          leaseTTLSeconds = mkOption {
            type = types.ints.between 1 9000000000;
            default = 60;
            description = "Requested lifetime of the etcd lease for a mesh instance. The agent renews it using the TTL returned by the server.";
          };
          endpoint = mkOption {
            type = types.nonEmptyStr;
            example = "http://main.etcd.internal:1023";
            description = "etcd client endpoint URL, reachable independently of the service mesh. Configure upstream servers and TLS trust on the local etcd proxy. An HTTPS endpoint is verified against the system trust store, which `security.pki.certificateFiles` extends.";
          };
          username = mkOption {
            type = types.nonEmptyStr;
            description = "etcd user for this machine's mesh agent. Each cluster in the same etcd needs a user of its own.";
          };
          password = mkOption {
            type = top.idr-lib.types.secret;
            example = lib.literalExpression ''{ sopsFile = ./mesh-etcd.enc.json; key = "password"; }'';
            description = "The etcd user's password. The RBAC machines also provide it from its source and become recipients of its SOPS file, so keep it in a file of its own; list RBAC machines of other projects in its recipientMachines. A reference stays local: also set the user's password on the RBAC machines.";
          };
          access = mkOption {
            type = types.raw;
            internal = true;
            readOnly = true;
            description = "The etcd access this machine's agent needs in this cluster, from which `idr-lib.meshRbac` derives its role. Disabled services keep their access.";
            default = let
              services = lib.filterAttrs (_: service: service.cluster == name) meshServices;
              write = lib.unique (lib.mapAttrsToList (_: service: service.id) services);
              peers = lib.concatMap (service: lib.attrNames service.peers) (lib.attrValues services);
            in {
              inherit (config) ipv6Prefix;
              user = config.username;
              # Other machines can provide a secret from its source, but not one
              # that only names a file of this machine.
              password =
                if config.password ? source
                then top.idr-lib.secretSourceOf config.password
                else null;
              inherit write;
              read = lib.subtractLists write (lib.unique peers);
            };
          };
        };
      }));
      default = {};
      description = "etcd clusters that this machine's services register in, by names that mean the same cluster on every machine. Each cluster holds a mesh of its own.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.etc.${setupTarget}.source = meshExe;
    # `idr-mesh status` for operators.
    environment.systemPackages = [meshPackage];
    idr.secrets-used =
      lib.attrValues passwords
      ++ lib.concatMap (service:
        lib.filter (secret: secret != null) ([service.tls.caSecret] ++ lib.mapAttrsToList (_: peer: peer.psk) service.peers)
        ++ lib.concatMap (declared: declared.secrets) (lib.attrValues service.declarations))
      (lib.attrValues meshServices);
    # The agent and netd read the enabled services from one generation.
    environment.etc."idr-mesh/services.json".text = builtins.toJSON {
      services = lib.mapAttrs (name: service: {
        inherit (service) id ipv6Prefix initialInstance;
        restartOnAddressChange = lib.optional service.restartOnAddressChange name ++ map (unit: "${name}-${unit}") service.restartUnitsOnAddressChange ++ lib.attrNames (lib.filterAttrs (_: member: member.restartOnAddressChange) service.joined);
        instanceName =
          if service.nameFile == null
          then service.instanceName
          else null;
        generated = service.nameFile != null;
        peers = lib.attrNames service.peers;
        maxInstances = lib.mapAttrs (_: peer: peer.maxInstances) service.peers;
        inherit (service) shared;
        trust = lib.filterAttrs (_: values: values != []) (lib.mapAttrs (_: peer: peer.trust) service.peers);
        reads = lib.filterAttrs (_: values: values != []) (lib.mapAttrs (_: peer: peer.shared) service.peers);
        # Only a unit that defines a reload command is reloaded.
        reload = service.reloadOnShared && toString (config.systemd.services.${name}.serviceConfig.ExecReload or "") != "";
        inherit (service) weight leases;
        leaseChecks = lib.concatMapAttrs (key: declared:
          lib.optionalAttrs (declared.lease != null) {
            ${declared.lease} = [
              (lib.getExe (pkgs.callPackage ./declaration {}))
              "check"
              "${declared.file}"
              (value name service key)
              "${given name}/${key}.json"
            ];
          })
        service.declarations;
        singleton =
          if service.singleton.enable
          then {
            inherit (service.singleton) readyFile readyMaxAgeSeconds healthTimeoutSeconds units;
            hostTable =
              if service.singleton.outerPeers == []
              then null
              else (import ./singleton-rules.nix {inherit lib;}).hostTable name;
          }
          else null;
        inherit (service) healthChecked;
      }) (lib.filterAttrs (name: _: config.systemd.services.${name}.enable) meshServices);
    };
    assertions = let
      services = lib.attrValues meshServices;
      known = cluster: cluster != null && cfg.etcd ? ${cluster};
      enabled = lib.filterAttrs (name: _: config.systemd.services.${name}.enable) meshServices;
    in [
      {
        assertion = lib.allUnique (lib.concatMap (service: lib.optional (lib.isString service.instanceName) [service.cluster service.id service.instanceName]) (lib.attrValues enabled));
        message = "Mesh workloads of one service on a machine need distinct idr.mesh.instanceName values.";
      }
      {
        assertion = lib.allUnique (lib.filter (path: path != null) (map (service: service.nameFile) (lib.attrValues enabled)));
        message = "Each generated mesh instance name needs its own file.";
      }
      {
        assertion = lib.allUnique (lib.mapAttrsToList (_: settings: settings.ipv6Prefix) cfg.etcd ++ [cfg.dns.ipv6Prefix cfg.published.ipv6Prefix]);
        message = "Each cluster in idr.mesh.etcd needs its own ipv6Prefix, which must also differ from idr.mesh.dns.ipv6Prefix and idr.mesh.published.ipv6Prefix.";
      }
      {
        # The agent reports a held lease every two seconds, for half the TTL.
        assertion = lib.all (service: (service.leases == [] && !service.singleton.enable) || !(known service.cluster) || cfg.etcd.${service.cluster}.leaseTTLSeconds >= 10) services;
        message = "Mesh services with leases need an etcd cluster in idr.mesh.etcd whose leaseTTLSeconds is at least 10.";
      }
      {
        assertion = cfg.portRange.from < cfg.portRange.to;
        message = "idr.mesh.portRange must contain at least two ports: one for health checks and at least one for WireGuard instances.";
      }
      {
        assertion = lib.all (cluster: builtins.match "[A-Za-z0-9_-]+" cluster != null) (lib.attrNames cfg.etcd);
        message = "Names of clusters in idr.mesh.etcd may contain only letters, digits, - and _.";
      }
      {
        assertion = lib.all (settings: builtins.match "https?://[^[:space:]]+" settings.endpoint != null) (lib.attrValues cfg.etcd);
        message = "idr.mesh.etcd.<name>.endpoint must be an HTTP or HTTPS URL.";
      }
      {
        assertion = cfg.defaultEtcd == null || known cfg.defaultEtcd;
        message = "idr.mesh.defaultEtcd must name a cluster in idr.mesh.etcd.";
      }
      {
        assertion = lib.all (service: known service.cluster && lib.all (link: known link.cluster) (lib.attrValues service.links)) services;
        message = "Each mesh service and peer needs a cluster in idr.mesh.etcd: set idr.mesh.defaultEtcd, or name a cluster in the service's idr.mesh.etcd or the peer's etcd.";
      }
      {
        assertion = lib.all (service: lib.all (peer: peer.psk != null) (lib.attrValues service.peers)) services;
        message = "Each mesh peer in its service's own cluster that is not linked needs a psk.";
      }
      {
        assertion = lib.all (service: lib.all (link: link.psk == null && link.trust == [] && link.shared == []) (lib.attrValues service.links)) services;
        message = "A linked mesh peer takes no psk, and cannot be trusted or have its shared values read: only a peer over WireGuard can.";
      }
    ];
  };
}
