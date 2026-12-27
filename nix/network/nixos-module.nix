top: {
  config,
  options,
  pkgs,
  lib,
  utils,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.network;
  physical = config.idr.network.physical.units;
  unitName = top.idr-lib.serviceUnitName;
  all = lib.listToAttrs (lib.reverseList (top.idr-lib.concatMapServices
    (name: service: [(lib.nameValuePair name service.idr.network)])
    config.system.services));
  declarations = lib.mapAttrsToList (name: n: n // {namespace = resolve name;}) cfg.namespaces ++ lib.attrValues selected;
  topology = import ./topology.nix {
    inherit lib config;
    inherit (top.idr-lib) enabledValues;
    services = lib.filterAttrs (name: _: config.systemd.services.${name}.enable) selected;
  };
  inherit (topology) spaces addresses connected resolve uplink;
  schema = import ./options.nix {
    inherit top;
    inherit lib addresses resolve spaces liveLinks;
    inherit (dns) serverAddress forwards;
    linkNames = dns.links;
    machine = cfg;
    # The standalone option reference evaluates IDR without NixOS.
    networkd = options.systemd.network or {};
  };
  extend = prefix: {
    name,
    config,
    ...
  }: let
    n = config.idr.network;
    unknown = lib.subtractLists n.units (n.restartUnitsOnAddressChange ++ lib.attrNames n.keepCapabilities.services);
    unit = unitName prefix name;
  in {
    options.idr.network = schema.service unit;
    config.assertions = [
      {
        assertion = unknown == [];
        message = "idr.network.keepCapabilities.services or restartUnitsOnAddressChange for ${unit} names units that idr.network.units does not list: ${lib.concatStringsSep ", " unknown}.";
      }
    ];
    options.services = services unit;
  };
  services = prefix:
    mkOption {
      type = types.attrsOf (types.submoduleWith {
        class = "service";
        modules = [(extend prefix)];
      });
    };
  requestsAddress = n: n.ipv4.enable || n.ipv4.address != null || n.ipv6.address != null;
  selected = lib.filterAttrs (name: n:
    cfg.providers ? ${name}
    || n.join != null
    || n.placement != null
    || n.mainTablePrefixes != []
    || n.links != {}
    || n.interfaces != {}
    || requestsAddress n
    || n.nftables.tables != {}
    || n.dns.upstream != null
    || n.dns.nameservers != []
    || n.dns.zones != {})
  all;
  devices =
    lib.mapAttrsToList (_: d: {
      inherit (d) name kind required parent addresses;
      namespace = resolve d.namespace;
      macAddress =
        if d.match.macAddress == null
        then null
        else lib.toLower d.match.macAddress;
      mode =
        if d.mode != null
        then d.mode
        else if d.kind == "ipvlan"
        then "l2"
        else "bridge";
    })
    cfg.interfaces;
  entries = lib.concatMapAttrs (unit: n:
    lib.genAttrs ([unit] ++ map (u: unitName unit u) n.units) (key: {
      inherit unit;
      net = n;
      keep =
        if unit == key
        then n.keepCapabilities.service
        else n.keepCapabilities.services.${lib.removePrefix "${unit}-" key} or [];
    }))
  selected;
  requirements =
    lib.mapAttrs (_: e: let
      n = e.net;
    in {
      inherit (n) namespace;
      requiredLinks =
        lib.filter (peer: connected.${n.namespace} ? ${peer})
        (map resolve (lib.attrNames (lib.filterAttrs (_: l: l.required) n.links)));
      interfaces = lib.mapAttrsToList (name: _: cfg.interfaces.${name}.name or name) (lib.filterAttrs (_: i: i.required) n.interfaces);
    })
    entries;
  rootNeeds = v6: let
    matches = ip: lib.hasInfix ":" ip == v6;
    # Bridges can already own global forwarding. Require the forward
    # firewall when IDR would otherwise switch it on for the whole host.
    key =
      if v6
      then "net.ipv6.conf.all.forwarding"
      else "net.ipv4.ip_forward";
    enabled = lib.elem (config.boot.kernel.sysctl.${key} or null) [true 1 "1"];
    publishes = p: (p.address == null || matches p.address) && lib.any matches p.sources;
  in
    lib.any (s:
      lib.any (route: lib.any matches route.destinations) (s.links.root.routes or [])
      || lib.any publishes (s.links.root.publish or []))
    (lib.attrValues members)
    || (!enabled
      && lib.any (l:
        lib.any (r: lib.any matches r.destinations) l.routes
        && lib.any (n: lib.any matches n.sources) l.natSources)
      (lib.attrValues (liveLinks "root")));
  rootForwards = rootNeeds false || rootNeeds true;
  rootFiltered = config.networking.nftables.enable && config.networking.firewall.enable && config.networking.firewall.filterForward;
  providerEnabled = name: !(cfg.providers ? ${name}) || cfg.providers.${name}.enabled;
  members = lib.filterAttrs (name: _: providerEnabled name) spaces;
  liveLinks = name: lib.intersectAttrs members connected.${name};
  pkg = pkgs.callPackage ./. {};
  args = {inherit spaces addresses connected resolve uplink entries pkg members declarations liveLinks;};
  dns = import ./dns.nix (args // {inherit config lib pkgs top;});
  inherit (import ./proxies.nix (args // {inherit config lib pkgs utils dns top;})) redirects proxyConfig labels proxyNames;
  # Declared by the machine's connectivity service, where it is imported.
  connectivity = config.idr.connectivity.enable or false;
  spec = {
    version = 1;
    inherit (cfg.physical) excludedInterfaces;
    interval = cfg.reconcileSeconds;
    inherit connectivity;
    wireguardMTU = lib.optionals (cfg.wireguardMTU.enable || connectivity) (map (device: {
        inherit (device) interface maxPathMTU fallbackMTU;
        adaptive = cfg.wireguardMTU.enable;
        namespace = resolve device.namespace;
        transportNamespace = resolve device.transportNamespace;
      })
      (top.idr-lib.enabledValues cfg.wireguardMTU.interfaces));
    namespaces = dns.augment (lib.mapAttrs (name: s: let
      netdevs = lib.concatMap (d:
        lib.optional (d.enable && d.netdevConfig ? Name) {
          nic = d.netdevConfig.Name;
          kind = d.netdevConfig.Kind;
          configuration = builtins.hashString "sha256" (utils.systemdUtils.network.units.netdevToUnit d);
        }) (lib.attrValues s.networkd.netdevs);
    in
      addresses.${name}
      // {
        inherit (s) path public tables mainTablePrefixes;
        inherit netdevs;
        uplinkInput = cfg.namespaces.${name}.firewall.uplinkInput or "";
        links = liveLinks name;
        redirects = redirects.${name} or [];
        protected = s.provider.protected or [];
        uplinks =
          if name == "physical"
          then cfg.physical.uplinks
          else if s.host
          then null
          else map (d: d.name) (lib.filter (d: d.namespace == name) devices) ++ map (d: d.nic) netdevs;
        reservedUDP = lib.optionals (name == uplink) (map (e: e.port) (lib.filter (e: e.proto == "udp") (cfg.physical.reservedPorts ++ cfg.reservedPorts)));
      })
    members);
    units = lib.filterAttrs (key: r: members ? ${r.namespace} && config.systemd.services.${key}.enable) requirements;
    inherit devices;
    proxies = labels;
  };
  generation = builtins.hashString "sha256" (builtins.toJSON spec);
  file = pkgs.writeText "idr-network.json" (builtins.toJSON (spec // {inherit generation;}));
  checked = pkgs.runCommand "idr-network-checked.json" {} ''
    ${lib.getExe pkg} check ${pkgs.buildPackages.lklWithFirewall.lib}/lib/liblkl-hijack.so ${file}
    ln -s ${file} "$out"
  '';
  service = key: entry: let
    n = entry.net;
    name = n.namespace;
    private = !lib.elem name ["physical" "root"];
    drop = lib.subtractLists entry.keep ["CAP_NET_ADMIN" "CAP_NET_RAW" "CAP_SYS_ADMIN"];
  in
    lib.mkMerge [
      (lib.mkIf (name == "physical") (physical.client {}))
      (lib.mkIf (!private) (dns.hostService name))
      {
        wants = ["idr-network-prepare.service"];
        after = ["idr-network-prepare.service"];
        serviceConfig.ExecStartPre = lib.mkBefore ["/etc/idr-network/bin/idr-network wait ${key} ${toString cfg.activationTimeoutSeconds}"];
      }
      (lib.mkIf private {
        serviceConfig =
          {
            NetworkNamespacePath = spaces.${name}.path or "/run/idr-network/invalid";
            InaccessiblePaths = ["/run/nscd"];
          }
          // lib.optionalAttrs n.confine {
            CapabilityBoundingSet = lib.mkAfter (lib.optional (drop != []) "~${lib.concatStringsSep " " drop}");
            NoNewPrivileges = true;
            RestrictNamespaces = true;
          };
      })
    ];
  check = import ./assertions.nix (args // {inherit config lib selected top rootForwards rootFiltered;});
in {
  key = toString ./nixos-module.nix;
  imports = [
    (lib.modules.importApply ./physical/physical.nix top)
    (lib.modules.importApply ./activation.nix {
      inherit checked pkg entries connected rootNeeds rootFiltered;
      inherit (top.idr-lib) hardening;
    })
    (lib.modules.importApply ./interfaces.nix args)
    (lib.modules.importApply ./telemetry.nix {inherit pkg proxyNames;})
  ];
  options.system.services = services "";
  options.idr.network = {
    enable = mkOption {
      type = types.bool;
      default = !config.boot.isContainer && config.networking.enableIPv6;
      defaultText = lib.literalMD "enabled outside containers when IPv6 is available";
      description = "Manage local network namespaces and links with IDR.";
    };
    prepareUnit = mkOption {
      type = types.str;
      readOnly = true;
      default = "idr-network-prepare.service";
      description = ''
        Systemd unit that prepares IDR-managed network namespaces at boot
        and during activation. Use it in wants and after for listeners that
        need a namespace before binding. It does not wait for publications
        or external connectivity.
      '';
    };
    namespaces = mkOption {
      type = types.attrsOf schema.namespace;
      default = {};
      description = "Network namespace declarations and contributions to existing namespaces, by name.";
    };
    interfaces = mkOption {
      type = types.attrsOf schema.hardware;
      default = {};
      description = "Machine interfaces assigned to namespaces.";
    };
    addresses = mkOption {
      type = types.raw;
      readOnly = true;
      default = addresses;
      defaultText = lib.literalMD "addresses computed from the declared networks";
      description = "Effective IPv6 and optional IPv4 addresses of each namespace.";
    };
    addressing = {
      ipv6Prefix = mkOption {
        type = types.str;
        default = "fd2e:9c41:57b3::/64";
        description = "Prefix for deterministic machine-local IPv6 addresses.";
      };
      ipv4Prefix = mkOption {
        type = types.str;
        default = "10.203.0.0/16";
        description = "Prefix for optional IPv4 addresses.";
      };
    };
    activationTimeoutSeconds = mkOption {
      type = types.ints.positive;
      default = 90;
      description = "Seconds to wait for a network generation to converge during a configuration switch.";
    };
    reconcileSeconds = mkOption {
      type = types.ints.positive;
      default = 30;
      description = "Maximum seconds between full network scans, in addition to kernel notifications.";
    };
    wireguardMTU = {
      enable = lib.mkEnableOption "per-peer WireGuard MTU adjustment using uplink routes and in-tunnel probes";
      maxPathMTU = mkOption {
        type = types.ints.between 1280 65535;
        default = 1500;
        description = "Upper limit in bytes for the outer IP packet, before subtracting WireGuard, UDP and IP headers. The route and its uplink can impose smaller limits.";
      };
      interfaces = mkOption {
        default = {};
        description = "WireGuard interfaces whose host routes IDR adapts to their transport paths. The mesh and host etcd register their interfaces automatically. With machine connectivity enabled, IDR also points their peers at the selected address of each remote machine.";
        type = types.attrsOf (types.submodule {
          options = {
            enable = mkOption {
              type = types.bool;
              default = true;
              description = "Adjust this interface when WireGuard MTU management or machine connectivity is enabled.";
            };
            interface = mkOption {
              type = types.strMatching "[a-zA-Z0-9_.-]{1,15}";
              description = "WireGuard device name.";
            };
            namespace = mkOption {
              type = types.str;
              default = "root";
              description = "Network namespace that holds the WireGuard interface.";
            };
            transportNamespace = mkOption {
              type = types.str;
              default = "physical";
              description = "Namespace where the interface was created and its UDP socket routes encrypted traffic.";
            };
            fallbackMTU = mkOption {
              type = types.nullOr (types.ints.between 1280 65455);
              default = null;
              description = "Allow IDR to raise the device MTU above this value for larger paths and restore it on retirement. With null, keep the device MTU as an additional ceiling.";
            };
            maxPathMTU = mkOption {
              type = types.ints.between 1280 65535;
              default = cfg.wireguardMTU.maxPathMTU;
              defaultText = lib.literalExpression "config.idr.network.wireguardMTU.maxPathMTU";
              description = "Outer IP packet size limit for this interface, in bytes.";
            };
          };
        });
      };
    };
    dns = {
      nameservers = mkOption {
        type = types.listOf types.nonEmptyStr;
        default = config.networking.nameservers;
        defaultText = lib.literalExpression "config.networking.nameservers";
        description = ''
          DNS servers for namespaces whose `dns.upstream` is `physical` or
          `root`. When empty, they use that namespace's systemd-resolved, which
          in `physical` queries the servers of the uplinks.
        '';
      };
      ipv6Prefix = mkOption {
        type = top.idr-lib.types.ulaPrefix;
        default = "fd2e:9c41:57b4";
        description = "IPv6 /48 for the shared namespace resolver, in three full lowercase groups.";
      };
      profiles = mkOption {
        type = types.raw;
        internal = true;
        default = dns.profiles;
        description = "Client addresses and interfaces of each resolver view.";
      };
    };
    activeProxies = mkOption {
      type = types.raw;
      internal = true;
      default = [];
      description = "Enabled local socket proxies with their resolved namespaces.";
    };
    proxyHosts = mkOption {
      type = types.attrsOf (types.attrsOf (types.listOf types.str));
      default = {};
      internal = true;
      description = "Loopback names for transparent socket proxies.";
    };
    providers = mkOption {
      type = types.attrsOf types.raw;
      default = {};
      internal = true;
      description = "Services providing their own namespace and optional resolver zones.";
    };
    reservedPorts = mkOption {
      type = types.listOf top.idr-lib.types.portRule;
      default = [];
      internal = true;
      description = "Ports reserved by uplink services.";
    };
  };
  config = lib.mkMerge [
    {assertions = check;}
    (lib.mkIf cfg.enable {
      environment.etc."idr-network/config.json".source = checked;
      environment.etc."idr-network/bin/idr-network".source = lib.getExe pkg;
      environment.systemPackages = [pkg];
      systemd.services = lib.mapAttrs (key: entry: {...}: service key entry) entries;
      # Without this, a resolver that knows no server sends every name to the
      # public resolvers that systemd lists by default.
      services.resolved.settings.Resolve.FallbackDNS = lib.mkDefault [];
      networking.dhcpcd.denyInterfaces = ["idr-local" "idr-dns" "idrn*" "idrp*" "idr-physical" "idr-root" "idrv*"];
    })
    (lib.mkIf (cfg.enable && (connected.root != {} || rootFiltered)) {
      # The network filter runs before the host firewall. The mark is set
      # only for a packet that passed the link-specific policy.
      networking.firewall = lib.mkMerge [
        (lib.mkIf config.networking.nftables.enable {
          extraInputRules = lib.mkIf (connected.root != {}) "iifgroup 4272 meta mark 0x494452 accept";
          # Established connections can still traverse a draining veth
          # after the last declared link to root has gone.
          extraReversePathFilterRules = ''iifgroup 4272 accept'';
          extraForwardRules = lib.mkIf config.networking.firewall.filterForward ''
            iifgroup 4272 meta mark 0x494452 accept
            oifgroup 4272 meta mark 0x494452 accept
          '';
        })
        (lib.mkIf (!config.networking.nftables.enable) {
          extraCommands = ''
            ${lib.optionalString (config.networking.firewall.checkReversePath != false) "ip46tables -t mangle -I nixos-fw-rpfilter -m devgroup --src-group 4272 -j RETURN"}
            iptables -A nixos-fw -m devgroup --src-group 4272 -m mark --mark 0x494452 -j ACCEPT
            ip6tables -A nixos-fw -m devgroup --src-group 4272 -m mark --mark 0x494452 -j ACCEPT
          '';
        })
      ];
      # The routes on IDR's links are safe from networkd, which does not manage
      # these links. Without ManageForeignRoutes, a restarted networkd forgets
      # its own routes and never withdraws them.
      systemd.network.config.networkConfig = lib.mkIf (config.systemd.network.enable && connected.root != {}) {
        ManageForeignRoutingPolicyRules = lib.mkDefault false;
      };
    })
    (lib.mkIf cfg.enable proxyConfig)
    (lib.mkIf cfg.enable dns.dnsConfig)
    (lib.optionalAttrs (options ? idr.telemetry) (lib.mkIf cfg.enable {
      idr.telemetry = {
        namespaces = lib.mapAttrs' (_: s: lib.nameValuePair s.path {unit = "idr-network-prepare.service";}) (lib.filterAttrs (name: s: !s.host && !(cfg.providers ? ${name})) spaces);
        unitNamespaces =
          lib.mapAttrs' (key: e: lib.nameValuePair "${key}.service" spaces.${e.net.namespace}.path)
          (lib.filterAttrs (_: e: e.net.namespace != "root" && spaces ? ${e.net.namespace} && !(cfg.providers ? ${e.net.namespace})) entries);
      };
    }))
  ];
}
