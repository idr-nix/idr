top: {
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) hardening;
  cfg = config.idr.mesh;
  machineId = config.idr.preset.base.id or null;
  port = types.ints.between 1 65535;
  inherit (import ./paths.nix {inherit lib;}) identity shared;
  value = name: service: declaration: "${shared name service}/values/${service.id}/${declaration}.json";
  # The instance's declarations, which the workload sees as
  # /run/idr-mesh/declarations.
  given = name: "/run/idr-mesh-declarations/${name}";
  meshPackage = pkgs.callPackage ./. {};
  meshExe = lib.getExe meshPackage;
  # A package-only switch must not tear down resources held by active oneshots.
  setupTarget = "idr-mesh/bin/idr-mesh";
  setupExe = "/etc/${setupTarget}";
  # The agent reads a cluster's password at each login, so a new password
  # needs no restart.
  overlapping = lib.filterAttrs (_: c: c.access.overlap != null) cfg.etcd;
  previous = lib.mapAttrs (cluster: c:
    top.idr-lib.secretFrom "mesh-etcd-${cluster}-previous" {
      previousOf = c.password;
      inherit (c.access.overlap) retainFor;
    })
  overlapping;
  passwords = map (c: c.password) (lib.attrValues cfg.etcd) ++ lib.attrValues previous;
  meshEtcd = {
    groups = lib.unique (map (password: password.group) passwords);
    # Only to start after the passwords exist.
    targets = lib.unique (map (password: password.restartTarget) passwords);
    clusters = pkgs.writeText "idr-mesh-etcd.json" (builtins.toJSON (lib.mapAttrsToList (cluster: settings:
      {
        inherit (settings) ipv6Prefix leaseTTLSeconds endpoint username;
        inherit (settings) acceptLegacyRegistrations;
        inherit (settings.access) registration;
        passwordFile = toString settings.password.path;
      }
      // lib.optionalAttrs (previous ? ${cluster}) {
        alternate = [settings.access.overlap.name (toString previous.${cluster}.path)];
      })
    cfg.etcd));
  };
  # Modular services can own subservices. Use their systemd unit names as
  # inventory keys, including when a subservice has the empty name.
  collect = select: name: service:
    select name service
    // lib.concatMapAttrs (child: collect select (top.idr-lib.serviceUnitName name child)) service.services;
  collectAll = select: lib.concatMapAttrs (collect select) config.system.services;
  attached = collectAll (name: service: let
    n = service.idr.network;
  in
    lib.optionalAttrs (n.join != null) (
      {${name} = {inherit (n) join restartOnAddressChange;};}
      // lib.genAttrs (map (u: "${name}-${u}") n.units) (unit: {
        inherit (n) join;
        restartOnAddressChange = lib.elem (lib.removePrefix "${name}-" unit) n.restartUnitsOnAddressChange;
      })
    ));
  joinedBy = lib.groupBy (unit: attached.${unit}.join) (lib.attrNames attached);
  declaredServices = collectAll (name: service:
    lib.optionalAttrs service.idr.mesh.enable {
      ${name} = {
        networkHelpers = lib.subtractLists service.idr.mesh.units service.idr.network.units;
        dataDir = service.idr.dataDirs.default.path or null;
        stateDirectory = service.idr.stateDirectories.default or null;
        inherit (service.idr.network) restartOnAddressChange restartUnitsOnAddressChange;
        inherit (service.idr.mesh) id instanceName initialInstance aliases dnsFallback etcd srv peers firewall shared reloadOnShared ipv4Placeholder units dependents weight leases tls declarations healthChecks healthChecked rolling;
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
  acknowledgements = import ./acknowledgements.nix {
    inherit lib pkgs;
    inherit (top.idr-lib) serviceUnitName;
    services = config.systemd.services;
  };
  # Gives each mesh service, sub-services too, its cluster and the cluster's
  # prefix.
  prefixModule = {config, ...}: {
    imports = [(lib.modules.importApply ./service-module.nix top)];
    options.services = mkOption {
      type = types.attrsOf (types.submoduleWith {
        class = "service";
        modules = [prefixModule];
      });
    };
    config = lib.mkIf config.idr.mesh.enable (lib.mkMerge [
      {
        idr.mesh.cluster = clusterOf config.idr.mesh;
        idr.mesh.ipv6Prefix = prefixOf (clusterOf config.idr.mesh);
      }
      (acknowledgements config)
    ]);
  };
  # Peers in the service's own cluster are reached over WireGuard, `peers`
  # here, and those in other clusters or declared with `link` over links on
  # this machine, `links`.
  meshServices = lib.mapAttrs configure declaredServices;
  templates = lib.mapAttrs (name: t:
    configure name (t
      // {
        peers = lib.mapAttrs (_: p:
          p
          // {
            link = false;
            etcd = null;
          })
        t.peers;
        singleton.enable = false;
        dynamic = true;
      }))
  cfg.templates;
  templateProfiles = lib.mapAttrs' (name: t: lib.nameValuePair "idr-template-${name}" t) templates;
  trustOf = service: lib.filterAttrs (_: values: values != []) (lib.mapAttrs (_: peer: peer.trust) service.peers);
  configure = name: declared: let
    cluster = clusterOf declared;
    joined =
      lib.genAttrs (joinedBy.${name} or []) (unit: attached.${unit})
      // lib.genAttrs (map (unit: "${name}-${unit}") declared.networkHelpers) (_: {
        # The provider already lists its helpers in restartUnitsOnAddressChange.
        restartOnAddressChange = false;
      });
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
      inherit (peer) names routes trust shared activeInbound psk dependency;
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
      nameFile = declared.instanceName.path or null;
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
    };
in {
  key = toString ./nixos-module.nix;

  imports = with lib.modules; [
    (top.idr-lib.blockSecretRotation "The mesh agent and the etcd RBAC controller need overlapping logins during a password change."
      (lib.optionals cfg.enable (lib.mapAttrsToList (_: c: c.password) (removeAttrs cfg.etcd (lib.attrNames overlapping)))))
    top.self.modules.nixos.private-groups
    top.self.modules.nixos.network
    top.self.modules.nixos.connectivity
    (importApply ../etcd/admission/machine.nix top)
    top.self.modules.nixos.systemd
    ../connectivity/physical/nixos-module.nix
    {
      assertions = [
        {
          assertion = cfg.enable || lib.all (name: !config.systemd.services.${name}.enable) (lib.attrNames declaredServices);
          message = "Mesh workloads require idr.mesh.enable on the machine.";
        }
      ];
    }
    (importApply ./access.nix top)
    (importApply ./singleton.nix {inherit hardening setupExe meshServices;})
    (importApply ./health.nix {inherit hardening meshExe;})
    (importApply ./netd.nix {inherit hardening meshExe;})
    (importApply ./netns.nix {inherit setupExe meshServices;})
    (importApply ./dns.nix {inherit setupExe meshServices;})
    (importApply ./firewall.nix {
      inherit setupExe;
      meshServices = meshServices // templateProfiles;
    })
    (importApply ./templates.nix {inherit top setupExe templates templateProfiles meshServices trustOf;})
    (importApply ./link.nix {inherit setupExe meshServices;})
    (importApply ./shared.nix {
      inherit hardening setupExe meshServices;
      directory = shared;
    })
    (importApply ./tls.nix {inherit meshServices identity shared;})
    (importApply ./declarations.nix {inherit hardening meshServices identity shared value given;})
    (importApply ./etcd.nix top)
    (importApply ./agent.nix {inherit hardening meshExe meshEtcd;})
    (importApply ./psk.nix {inherit meshExe meshServices;})
    (importApply ./telemetry.nix {inherit meshExe meshServices;})
    (importApply ./rolling.nix {inherit hardening setupExe meshServices meshEtcd;})
  ];

  options.system.services = mkOption {
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [prefixModule];
    });
  };

  options.idr.mesh = {
    enable = lib.mkEnableOption "the service WireGuard mesh";

    publicAddresses = mkOption {
      type = types.listOf top.idr-lib.types.ipAddress;
      default = [];
      example = ["2001:db8::10" "203.0.113.10"];
      description = "Advertise the first 129 distinct WireGuard endpoint addresses in the supplied order, each a plain IPv4 or IPv6 address without brackets or a prefix length. An empty list discovers publicly routable addresses on active interfaces, with IPv6 first.";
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
            type = top.idr-lib.types.ulaPrefix;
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
            description = "etcd client endpoint URL, reachable independently of the service mesh. Leave unset with `endpoints`. Otherwise configure upstream servers and TLS trust on the local etcd proxy. An HTTPS endpoint is verified against the system trust store, which `security.pki.certificateFiles` extends.";
          };
          username = mkOption {
            type = types.nonEmptyStr;
            description = "etcd user for this machine's mesh agent. Each cluster in the same etcd needs a user of its own.";
          };
          password = mkOption {
            type = top.idr-lib.types.secret;
            example = lib.literalExpression ''{ sopsFile = ./mesh-etcd.enc.json; key = "password"; generate.password = {}; }'';
            description = "The etcd user's password. The RBAC machines also provide it from its source and become recipients of its SOPS file, so keep it in a file of its own; list RBAC machines of other projects in its recipientMachines. A reference stays local: also set the user's password on the RBAC machines.";
          };
          passwordOverlap = mkOption {
            type = types.ints.unsigned;
            default = 86400;
            description = "Seconds to keep the preceding SOPS password usable during rollout. Set zero to cut it off immediately.";
          };
          registrationEpoch = mkOption {
            type = types.nullOr types.ints.unsigned;
            default = 0;
            description = "Generation of this machine's mesh registration authority. Increase together with a forced password rotation to withdraw all earlier registrations of this account. Set null on every machine of a mesh to keep using the legacy protocol.";
          };
          acceptLegacyRegistrations = mkOption {
            type = types.bool;
            default = false;
            description = "During adoption of registrationEpoch, keep connections to peers without a registration proof until every machine has upgraded.";
          };
          authorization = mkOption {
            type = types.nullOr (types.submodule {
              options = {
                authority = mkOption {
                  type = top.idr-lib.types.meshAuthority;
                  description = "Public signing authority returned by `idr-lib.meshAuthority` for this mesh.";
                };
                machine = mkOption {
                  type = types.strMatching "[0-9a-f]{12}";
                  default =
                    if machineId != null
                    then machineId
                    else throw "Set idr.mesh.etcd.${name}.authorization.machine or idr.preset.base.id.";
                  defaultText = lib.literalExpression "config.idr.preset.base.id";
                  description = "Stable identity of this machine in the mesh. Use a different identity for each enrollment.";
                };
              };
            });
            default = null;
            description = "Publish signed service permissions through this machine's own etcd user. Null leaves the workload list with the RBAC controller.";
          };
          access = mkOption {
            type = types.raw;
            internal = true;
            readOnly = true;
            description = "The etcd access this machine's agent needs in this cluster, from which `idr-lib.meshRbac` derives its role. Disabled services keep their access.";
            default = let
              services = lib.filterAttrs (_: service: service.cluster == name) (meshServices // templateProfiles);
              write = lib.unique (lib.mapAttrsToList (_: service: service.id) services);
              peers = lib.concatMap (service: lib.attrNames service.peers) (lib.attrValues services);
              access = {
                inherit (config) ipv6Prefix;
                user = config.username;
                inherit write;
                read = lib.subtractLists write (lib.unique peers);
              };
            in
              access
              // {
                registration =
                  lib.mapNullable (epoch: {
                    inherit epoch;
                    account = builtins.hashString "sha256" config.username;
                    root = "/idr/mesh/${config.ipv6Prefix}/registrations/v1/";
                    inherit (config) leaseTTLSeconds;
                  })
                  config.registrationEpoch;
                overlap =
                  if (config.password.source.sopsFile or null) == null
                  then null
                  else {
                    name = "${config.username}.idr-previous";
                    retainFor = config.passwordOverlap;
                  };
                # Other machines can provide a secret from its source, but not one
                # that only names a file of this machine.
                password =
                  if config.password ? source
                  then top.idr-lib.secretSourceOf config.password
                  else null;
              }
              // lib.optionalAttrs (config.authorization != null) {
                signed = {
                  inherit (config.authorization) authority;
                  grant =
                    access
                    // {
                      cluster = name;
                      inherit (config.authorization) machine;
                      read = lib.sort builtins.lessThan access.read;
                      write = lib.sort builtins.lessThan access.write;
                    };
                };
              };
          };
        };
      }));
      default = {};
      description = "etcd clusters that this machine's services register in, by names that mean the same cluster on every machine. Each cluster holds a mesh of its own.";
    };
  };

  config = lib.mkIf cfg.enable {
    idr.connectivity.publicAddresses = lib.mkDefault cfg.publicAddresses;
    idr.connectivity.allowedPorts = [cfg.portRange];
    idr.network.wireguardMTU.interfaces = lib.mapAttrs' (namespace: _:
      lib.nameValuePair "mesh-${namespace}" {
        inherit namespace;
        interface = "idr-mesh";
        fallbackMTU = 1420;
      }) (lib.filterAttrs (name: _: config.systemd.services.${name}.enable) meshServices);
    idr.network.reservedPorts = [
      {
        proto = "udp";
        port = cfg.portRange;
      }
    ];
    systemd.services = lib.concatMapAttrs (name: service: lib.mapAttrs (_: _: import ./workload.nix name) service.joined) meshServices;
    environment.etc.${setupTarget}.source = meshExe;
    # `idr-mesh status` for operators.
    environment.systemPackages = [meshPackage];
    idr.secrets-used =
      passwords
      ++ lib.concatMap (service:
        lib.filter (secret: secret != null) ([service.tls.caSecret] ++ lib.mapAttrsToList (_: peer: peer.psk) service.peers)
        ++ lib.concatMap (declared: declared.secrets) (lib.attrValues service.declarations))
      (lib.attrValues meshServices);
    # The agent and netd read the enabled services from one generation.
    environment.etc."idr-mesh/services.json".text = builtins.toJSON {
      transportPorts = [(cfg.portRange.from + 1) cfg.portRange.to];
      templates =
        lib.mapAttrs (_: service: {
          inherit (service) id ipv6Prefix weight pool detailedMetrics;
          peers = lib.attrNames service.peers;
          maxInstances = lib.mapAttrs (_: peer: peer.maxInstances) service.peers;
          trust = trustOf service;
        })
        templates;
      services = lib.mapAttrs (name: service: {
        inherit (service) id ipv6Prefix initialInstance aliases dnsFallback;
        restartOnAddressChange = lib.optional service.restartOnAddressChange name ++ map (unit: "${name}-${unit}") service.restartUnitsOnAddressChange ++ lib.attrNames (lib.filterAttrs (_: member: member.restartOnAddressChange) service.joined);
        instanceName =
          if service.nameFile == null
          then service.instanceName
          else null;
        generated = service.nameFile != null;
        peers = lib.attrNames service.peers;
        maxInstances = lib.mapAttrs (_: peer: peer.maxInstances) service.peers;
        inherit (service) shared;
        trust = trustOf service;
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
        availability = lib.filterAttrs (_: value: value != null) {inherit (service.rolling) minReady maxUnavailable;};
        maxConcurrentRestarts = service.rolling.maxConcurrency;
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
        assertion = lib.allUnique (lib.mapAttrsToList (_: settings: settings.ipv6Prefix) cfg.etcd ++ [config.idr.network.dns.ipv6Prefix]);
        message = "Each cluster in idr.mesh.etcd needs its own ipv6Prefix, which must also differ from idr.network.dns.ipv6Prefix.";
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
