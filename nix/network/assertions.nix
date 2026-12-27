{
  lib,
  config,
  top,
  spaces,
  selected,
  members,
  rootForwards,
  rootFiltered,
  addresses,
  resolve,
  connected,
  uplink,
  ...
}: let
  cfg = config.idr.network;
  inherit (top.idr-lib) portsOverlap;
  checks = attrs: f: lib.concatLists (lib.mapAttrsToList f attrs);
  known = name: members ? ${resolve name};
  distinct = xs: lib.allUnique (lib.filter (x: x != null) xs);
  # Other CIDR intersections are checked at build time.
  coversFamily = a: b:
    lib.any (network:
      lib.elem network a.sources
      && lib.any (s: lib.hasInfix ":" s == lib.hasInfix ":" network) b.sources)
    top.idr-lib.allNetworks;
  conflict = a: b:
    (a.interface == null || b.interface == null || a.interface == b.interface)
    && (a.address == null || b.address == null || a.address == b.address)
    && portsOverlap a b
    && (lib.intersectLists a.sources b.sources != [] || coversFamily a b || coversFamily b a);
  disjoint = xs: xs == [] || (!lib.any (conflict (lib.head xs)) (lib.tail xs) && disjoint (lib.tail xs));
  # Only selectors of the same rank can tie. IP spellings and CIDR
  # intersections are checked after normalization at build time.
  unambiguous = links: let
    routes = lib.concatLists (lib.mapAttrsToList (peer: l:
      lib.concatMap (r:
        map (dest: {
          rank = builtins.toJSON [
            dest
            r.priority
            r.proto
            (
              if r.port == null
              then null
              else (r.port.to or r.port) - (r.port.from or r.port)
            )
          ];
          path = [peer r.interface r.masquerade];
          inherit (r) proto port;
        })
        r.destinations)
      l.routes)
    links);
    separate = xs:
      xs
      == []
      || (let
        first = lib.head xs;
        rest = lib.tail xs;
      in
        lib.all (r: first.path == r.path || (first.port != null && !portsOverlap first r)) rest
        && separate rest);
  in
    lib.all separate (lib.attrValues (lib.groupBy (r: r.rank) routes));
  publications = name: lib.concatMap (s: s.links.${name}.publish or []) (lib.attrValues members);
  declared = lib.attrNames cfg.providers;
  inherit (cfg.physical) ssh;
  usableName = name: !(lib.elem name ["." ".." "lo"]) && builtins.match "idr[-pvn].*" name == null;
  reserved = cfg.physical.reservedPorts ++ cfg.reservedPorts;
  v4 = lib.splitString "/" cfg.addressing.ipv4Prefix;
  v6 = lib.network.ipv6.fromString cfg.addressing.ipv6Prefix;
in
  [
    {
      assertion = cfg.enable || (cfg.namespaces == {} && cfg.interfaces == {} && declared == [] && selected == {} && !cfg.physical.enable);
      message = "Enable idr.network to use network placement, network namespaces or assigned interfaces.";
    }
    {
      assertion = !cfg.enable || config.networking.enableIPv6;
      message = "idr.network needs networking.enableIPv6 for namespace addresses and DNS.";
    }
    {
      assertion = !rootForwards || rootFiltered;
      message = "Routes and publications through root need the nftables firewall with networking.firewall.filterForward enabled.";
    }
    {
      assertion = lib.all (name: !(lib.elem name ["root" "physical"])) declared;
      message = "root and physical are reserved network namespace names.";
    }
    {
      assertion = lib.length v4 == 2 && top.idr-lib.isIPv4 (lib.head v4) && builtins.match "[0-9]{1,2}" (lib.last v4) != null && lib.toInt (lib.last v4) <= 32 && lib.hasInfix "/" cfg.addressing.ipv6Prefix && v6.prefixLength <= 128;
      message = "idr.network.addressing needs IPv4 and IPv6 CIDR prefixes.";
    }
    {
      assertion = distinct (map (a: a.ipv4) (lib.attrValues addresses)) && distinct (map (a: a.ipv6) (lib.attrValues addresses));
      message = "Two namespaces have the same address. Set an explicit ipv4.address or ipv6.address on one of them.";
    }
    {
      assertion = lib.all (e: !lib.any (portsOverlap e) reserved) (publications uplink);
      message = "A published port would intercept a listener reserved on the uplink.";
    }
    {
      assertion =
        !ssh.routed
        || lib.all (port:
          lib.any (p: p.early && p.proto == "tcp" && p.port == port) (connected.root.physical.publish or []))
        ssh.ports;
      message = "Keep the automatic SSH publications when overriding root.links.physical.publish, or set services.openssh.startWhenNeeded.";
    }
    {
      assertion = !ssh.routed || (connected.root.physical.symmetric or true);
      message = "Routed SSH needs a return path. Keep root.links.physical.symmetric enabled or use services.openssh.startWhenNeeded to listen in physical.";
    }
  ]
  ++ checks selected (name: n: let
    provider = cfg.providers ? ${name};
    unit = config.systemd.services.${name}.serviceConfig;
  in [
    {
      assertion = !provider || (n.join == null && n.placement == null);
      message = "${name} already provides its own namespace and cannot set idr.network.join or placement.";
    }
    {
      assertion = n.join == null || (n.placement == null && (!config.systemd.services.${name}.enable || known n.join));
      message = "idr.network.join of ${name} must name an enabled namespace and cannot be combined with placement.";
    }
    {
      assertion = !config.systemd.services.${name}.enable || lib.all (peer: !n.links.${peer}.required || known peer) (lib.attrNames n.links);
      message = "Required links of ${name} must point to enabled namespaces.";
    }
    {
      assertion = n.namespace != "root" || (!(unit ? NetworkNamespacePath) && !(lib.elem (unit.PrivateNetwork or false) [true "true" "yes" "1" "on"]));
      message = "idr.network.placement selects root for ${name}, but its unit requests a separate network.";
    }
    {
      assertion = lib.all (i: cfg.interfaces ? ${i} && resolve cfg.interfaces.${i}.namespace == n.namespace) (lib.attrNames n.interfaces);
      message = "A required interface of ${name} does not belong to namespace ${n.namespace}.";
    }
  ])
  ++ checks spaces (name: s:
    [
      {
        assertion = builtins.match "[a-zA-Z0-9_@.-]{1,225}" name != null && !(lib.elem name ["." ".." "@dns"]);
        message = "Invalid network namespace name '${name}'.";
      }
      {
        assertion = lib.all (t: builtins.match "[A-Za-z_][A-Za-z0-9_]{0,63}" t.name != null && !(lib.hasPrefix "idr_network" t.name || lib.elem t.name (s.provider.reservedTables or []) || (name == "physical" && cfg.physical.tables ? ${t.name}))) s.tables;
        message = "Namespace ${name} has an invalid or reserved nftables table name.";
      }
      {
        assertion = unambiguous s.links;
        message = "Routes of equal specificity and priority overlap in ${name}. Choose distinct priorities.";
      }
      {
        assertion = lib.all (d: !d.enable || usableName (d.netdevConfig.Name or "")) (lib.attrValues s.networkd.netdevs);
        message = "A networkd device in ${name} uses a name reserved for namespace infrastructure.";
      }
      {
        assertion = !s.host || lib.all (key: resolve key != name || (cfg.namespaces.${key}.networkd.networks == {} && cfg.namespaces.${key}.networkd.netdevs == {})) (lib.attrNames cfg.namespaces);
        message = "Set systemd.network.networks and systemd.network.netdevs on the machine for ${name}.";
      }
      {
        assertion = disjoint (publications name);
        message = "Published addresses, interfaces, protocols and ports overlap in namespace ${name}.";
      }
      {
        assertion = lib.allUnique (map (l: l.device) (lib.attrValues connected.${name}));
        message = "Two network links in ${name} have the same device name.";
      }
    ]
    ++ checks s.links (peer: link: [
      {
        assertion = name != peer && spaces ? ${peer};
        message = "The link from ${name} to ${peer} must connect two different local namespaces.";
      }
      {
        assertion = !link.required || !known name || known peer;
        message = "The required link from ${name} to ${peer} needs an enabled namespace.";
      }
      {
        assertion = lib.all (entry: lib.isInt entry.port || entry.port == null || entry.port.from <= entry.port.to) (link.publish ++ link.inbound ++ link.routes);
        message = "A port range between ${name} and ${peer} ends before it starts.";
      }
      {
        assertion = lib.all (entry: entry.targetPort == null || lib.isInt entry.port || entry.port.from == entry.port.to) link.publish;
        message = "A publication from ${peer} to ${name} can remap only one port.";
      }
      {
        assertion = lib.all (entry: entry.port == null || entry.proto != null) link.routes;
        message = "A route from ${name} through ${peer} with a port needs a protocol.";
      }
    ]))
  ++ checks cfg.interfaces (key: d: [
    {
      assertion =
        known d.namespace
        && !spaces.${resolve d.namespace}.host
        && usableName d.name
        && (
          if d.kind == "dedicated"
          then d.match.macAddress != null && d.parent == null && d.mode == null
          else
            d.parent
            != null
            && d.match.macAddress == null
            && (d.mode
              == null
              || lib.elem d.mode (
                if d.kind == "ipvlan"
                then ["l2" "l3" "l3s"]
                else ["bridge" "private" "vepa" "passthru"]
              ))
        );
      message = "Assign ${key} to a private namespace with a MAC for a dedicated device or a parent for a virtual one.";
    }
  ])
