{
  lib,
  pkgs,
  config,
  top,
  spaces,
  members,
  liveLinks,
  addresses,
  connected,
  resolve,
  uplink,
  entries,
  declarations,
  ...
}: let
  cfg = config.idr.network;
  hash = builtins.hashString "sha256";
  serverName = "@dns";
  serverPath = "/run/idr-network/dns/namespace";
  serverAddress = "${cfg.dns.ipv6Prefix}:0000:0000:0000:0000:0053";
  hasUpstream = d: d.nameservers != [] || d.upstream != null;
  clients = lib.filterAttrs (name: s: !s.host || hasUpstream s.dns || s.dns.zones != {} || connected.${name} != {}) spaces;
  active = lib.filterAttrs (name: s:
    members ? ${name}
    && (!s.host || hasUpstream s.dns || s.dns.zones != {} || liveLinks name != {}))
  clients;
  profiles =
    lib.mapAttrs (name: _: {
      inherit serverAddress;
      clientAddress = addresses.${name}.ipv6;
      interface = "d${builtins.substring 0 14 (hash name)}";
    })
    clients;
  firewall = import ./dns-firewall.nix {inherit lib profiles serverAddress;};
  end = device: inbound: {
    inherit device inbound;
    ipv4 = false;
    required = true;
    symmetric = false;
    input = "";
    output = "";
    publish = [];
    routes = [];
    channel = null;
  };
  augment = namespaces: let
    present = lib.intersectAttrs active profiles;
    server = {
      path = serverPath;
      public = "/run/netns/idr-${serverName}";
      ipv6 = serverAddress;
      ipv4 = null;
      links = lib.mapAttrs (_: p:
        end p.interface (map (proto: {
          inherit proto;
          port = 53;
        }) ["tcp" "udp"]))
      present;
      tables = [
        (import ./dns-firewall.nix {
          inherit lib serverAddress;
          profiles = present;
        }).server
      ];
      redirects = [];
      uplinks = null;
      reservedUDP = [];
      protected = [];
    };
  in
    lib.mapAttrs (name: s:
      s
      // lib.optionalAttrs (present ? ${name}) {
        links = s.links // {${serverName} = end "idr-dns" [];};
        tables = s.tables ++ [(firewall.client profiles.${name})];
      })
    namespaces
    // lib.optionalAttrs (present != {}) {${serverName} = server;};

  # A dedicated socket pair carries DNS to the requested resolver. The
  # central resolver has no general route to any upstream network.
  via = d:
    if d.upstream == null
    then uplink
    else resolve d.upstream;
  stub = config.services.resolved.settings.Resolve.DNSStubListener or true;
  stubAvailable = config.services.resolved.enable && (stub == true || lib.elem (lib.toLower (toString stub)) ["yes" "on" "true" "1"]);
  servers = d:
    if d.nameservers != []
    then d.nameservers
    else if !(hasUpstream d)
    then []
    else if !lib.elem (via d) ["root" "physical"]
    then [serverAddress]
    else if cfg.dns.nameservers != []
    then cfg.dns.nameservers
    else lib.optional stubAvailable "127.0.0.53";
  upstream = d:
    map (ip: let
      dest = via d;
      key = hash (builtins.toJSON [dest ip]);
      address = lib.concatStringsSep "." (["127"] ++ lib.genList (i: toString (1 + lib.mod (lib.fromHexString (builtins.substring (2 * i) 2 key)) 254)) 3);
    in {
      inherit ip dest key;
      listen = "${address}:5300";
    }) (servers d);
  upstreams = views: lib.unique (lib.concatMap (s: lib.concatMap upstream ([s.dns] ++ lib.attrValues s.dns.zones)) (lib.attrValues views));
  targets = upstreams clients;
  used = upstreams active;
  # Service names must be known before systemd can tell us which
  # contributors are enabled. A zone's upstream and server addresses
  # may come from different declarations.
  candidates =
    lib.concatMap (parts: let
      endpoints = lib.unique (lib.concatMap (part: servers part) parts);
    in
      lib.concatMap (dest:
        upstream {
          upstream = dest;
          nameservers = endpoints;
        }) (lib.unique (map via parts)))
    (lib.attrValues (lib.zipAttrs (map (n:
      lib.mapAttrs' (zone: d: lib.nameValuePair (builtins.toJSON [n.namespace zone]) d)
      (n.dns.zones // {"" = n.dns;}))
    declarations)));
  proxyList = lib.concatMap (t:
    map (proto: {
      inherit proto;
      name = "idr-network-resolver-${builtins.substring 0 16 t.key}-${proto}";
      src = serverName;
      enabled = lib.elem t used;
      dst = t.dest;
      listener = t.listen;
      target = "${top.idr-lib.normalizeHost t.ip}:53";
      host = null;
      idleSeconds = 30;
      maxConnections = 512;
    }) ["udp" "tcp"]);
  proxies = proxyList targets;
  proxyNames = map (p: p.name) (proxyList candidates);
  suffix = "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?";
  validName = name: lib.stringLength name <= 253 && lib.all (label: builtins.match suffix (lib.toLower label) != null) (lib.splitString "." name);
  links = name:
    lib.mapAttrs (peer: l: let
      aliases = clients.${name}.links.${peer}.names or [];
    in {
      names = aliases ++ lib.optional (builtins.match suffix (lib.toLower peer) != null) "${lib.toLower peer}.link.idr";
      ips = [addresses.${peer}.ipv6] ++ lib.optional l.ipv4 addresses.${peer}.ipv4;
    })
    (liveLinks name);
  aliases = name:
    lib.concatStrings (lib.mapAttrsToList (_: l:
      lib.optionalString (l.names != []) (lib.concatMapStrings (ip: "${ip} ${lib.concatStringsSep " " l.names}\n") l.ips))
    (links name))
    + lib.concatStrings (lib.mapAttrsToList (address: names: "${address} ${lib.concatStringsSep " " names}\n") (cfg.proxyHosts.${name} or {}));
  forward = d: let
    endpoints = map (target: target.listen) (upstream d);
  in
    "forward . "
    + (
      if endpoints == []
      then "[::1]:5300"
      else lib.concatStringsSep " " endpoints
    );
  view = name: condition: ''
    bind ::
    errors
    view ${hash name}${lib.optionalString (condition != null) "-private"} {
      expr incidr(client_ip(), '${addresses.${name}.ipv6}/128')${lib.optionalString (condition != null) " && (${condition})"}
    }
  '';
  corefile = pkgs.writeText "idr-network-Corefile" (
    lib.concatStrings (lib.mapAttrsToList (name: s: let
      records = aliases name;
      localRecords = lib.optionalString (records != "") ''
        hosts ${pkgs.writeText "idr-network-aliases" records} {
          fallthrough
        }
      '';
      zone = condition: domain: body: ''
        ${domain}:53 {
          ${view name condition}
          ${body}
        }
      '';
      # A provider can claim individual names even within a forwarded zone.
      # A failed local lookup must not reach the ordinary upstream.
      private = s.provider.privateNames or null;
      forwarded = domain: d:
        lib.optionalString (private != null) (zone private.condition domain private.body)
        + zone null domain ''
          ${localRecords}
          ${forward d}
        '';
    in
      lib.concatStrings (lib.mapAttrsToList (zone null) (s.provider.zones or {}))
      + lib.concatStrings (lib.mapAttrsToList forwarded s.dns.zones)
      + forwarded "." s.dns)
    active)
    + ''
      .:5300 {
        bind ::1
        template IN ANY {
          rcode REFUSED
        }
      }
      .:53 {
        bind ::
        errors
        on startup ${systemdNotify} --ready
        template IN ANY {
          rcode REFUSED
        }
      }
    ''
  );
  nsswitch =
    pkgs.runCommand "idr-network-nsswitch.conf" {
      idrNssSource = config.environment.etc."nsswitch.conf".source;
    } ''
      ${lib.getExe pkgs.buildPackages.gawk} '
        /^[[:space:]]*hosts[[:space:]]*:/ { hosts = 1 }
        hosts { hosts = /\\$/; next }
        { print }
        END { print "hosts: files dns" }
      ' "$idrNssSource" > "$out"
    '';
  # Host entries take precedence over DNS. Only a namespace with
  # an upstream inherits non-loopback entries from the machine.
  hosts = pkgs.writeText "idr-network-hosts" (''
      127.0.0.1 localhost
      ::1 localhost
    ''
    + lib.concatStrings (lib.mapAttrsToList (address: names: "${address} ${lib.concatStringsSep " " names}\n")
      (lib.filterAttrs (address: names: names != [] && (lib.hasPrefix "127.0.0." address || address == "::1")) config.networking.hosts)));
  # NSS can return every address for a name. Remove shadowed aliases
  # individually so the other names on the same line still resolve.
  mergeHosts = name: base: let
    local = pkgs.writeText "idr-network-local-hosts" (aliases name);
    root = pkgs.writeText "idr-network-root-aliases" (aliases "root");
    skip = lib.optionalString (name != "physical") ''$1 ~ /^127\./ && $1 !~ /^127\.0\.0\./ { next }'';
  in
    pkgs.runCommand "idr-network-hosts" {} ''
      ${lib.getExe pkgs.buildPackages.gawk} '
        FILENAME == ARGV[1] {
          for (i = 2; i <= NF; i++) shadow[tolower($i)] = 1
          print; next
        }
        FILENAME == ARGV[2] {
          for (i = 2; i <= NF; i++) generated[$1, tolower($i)] = 1
          next
        }
        ${skip}
        {
          keep = 0
          for (i = 2; i <= NF && $i !~ /^#/; i++) {
            if (tolower($i) in shadow || ($1, tolower($i)) in generated) $i = ""
            else keep = 1
          }
          if (keep || NF < 2 || $1 ~ /^#/) print
        }
      ' ${local} ${root} ${base} > "$out"
    '';

  userNss = pkgs.linkFarm "idr-network-user-nss" [
    {
      name = "libnss_systemd.so.2";
      path = "${config.systemd.package}/lib/libnss_systemd.so.2";
    }
  ];
  private = lib.filterAttrs (_: s: !s.host) spaces;
  resolverFile = pkgs.writeText "idr-network-resolver.conf" "nameserver ${serverAddress}\n";
  resolverFiles = lib.mapAttrs' (name: _: lib.nameValuePair "${name}.conf" resolverFile) private;
  clientsFor = name: lib.filterAttrs (_: e: e.net.namespace == name) entries;
  service = name: e: let
    change = e.net.onResolversChange;
    file = resolverFile;
  in {
    environment.LD_LIBRARY_PATH = lib.mkDefault "${userNss}";
    wants = ["idr-network-resolv@${name}.service" "idr-network-dns.service"];
    after = ["idr-network-resolv@${name}.service" "idr-network-dns.service"];
    restartTriggers = lib.optional (change == "restart") file;
    reloadTriggers = lib.optional (change == "reload") file;
    serviceConfig = {
      BindReadOnlyPaths =
        # /etc/resolv.conf points into resolved's runtime directory. Replacing
        # the stub there would detach the file bind in every running service.
        lib.optional config.services.resolved.enable "/run/idr-network-resolv:/run/systemd/resolve"
        ++ [
          "/run/idr-network-resolv/${name}.conf:/etc/resolv.conf"
          "${nsswitch}:/etc/nsswitch.conf"
          "/etc/idr-network/views/${name}:/etc/idr-network/views/root"
        ];
      IPAddressAllow = ["${serverAddress}/128"];
      InaccessiblePaths = ["/run/nscd"];
    };
  };
  inherit (top.idr-lib) hardening;
  systemctl = lib.getExe' config.systemd.package "systemctl";
  systemdNotify = lib.getExe' config.systemd.package "systemd-notify";
  physical = config.idr.network.physical.units;
  resolverUnit = name:
    if name == "physical"
    then "idr-physical-resolved"
    else "systemd-resolved";
  delegate = name: s: let
    domains = lib.optional (hasUpstream s.dns) "~." ++ map (d: "~${d}") (lib.unique (["link.idr"] ++ lib.attrNames s.dns.zones));
  in
    pkgs.writeText "idr-network-${name}.dns-delegate" ''
      [Delegate]
      DNS=${serverAddress}
      Domains=${lib.concatStringsSep " " domains}
      DefaultRoute=${lib.boolToYesNo (hasUpstream s.dns)}
    '';
  delegates = lib.mapAttrs delegate (lib.filterAttrs (_: s: s.host && config.services.resolved.enable) active);
  validTargets = lib.all (t:
    spaces ? ${t.dest}
    && (spaces.${t.dest}.provider.enabled or true)
    && (top.idr-lib.isIPv4 t.ip || top.idr-lib.isIPv6 t.ip))
  targets;
  # The longest matching rule for a name.
  rule = domain: current: let
    matches = lib.filter (zone: domain == zone || lib.hasSuffix ".${zone}" domain) (lib.attrNames current.zones);
    best = lib.foldl' (a: b:
      if lib.stringLength a > lib.stringLength b
      then a
      else b) ""
    matches;
  in
    current.zones.${best} or current;
  # A cycle can start in a default route and return through a more
  # specific zone, so check each suffix.
  acyclic = domain: visited: name: let
    choice = rule domain clients.${name}.dns;
    dest = via choice;
  in
    !(clients ? ${name})
    || (!(lib.elem name visited)
      && (choice.upstream
        == null
        || choice.nameservers != []
        || (lib.elem dest ["root" "physical"] && cfg.dns.nameservers != [])
        || acyclic domain ([name] ++ visited) dest));
  validate = name: s: let
    specs = [s.dns] ++ lib.attrValues s.dns.zones;
    checkForward = domain: d: let
      count = lib.length (servers d);
    in {
      assertion = count <= 15;
      message = "CoreDNS accepts at most 15 forwarders for ${domain} in ${name}, got ${toString count}.";
    };
    hostnames = lib.concatMap (l: l.names) (lib.attrValues (links name)) ++ lib.concatLists (lib.attrValues (cfg.proxyHosts.${name} or {}));
  in
    [(checkForward "." s.dns)]
    ++ lib.mapAttrsToList checkForward s.dns.zones
    ++ [
      {
        assertion = lib.all (domain: acyclic domain [] name) ([""] ++ lib.attrNames s.dns.zones);
        message = "DNS forwarding in ${name} leads back to the same namespace.";
      }
      {
        assertion = !s.host || config.services.resolved.enable || !(hasUpstream s.dns || s.dns.zones != {});
        message = "Enable systemd-resolved to forward DNS queries from ${name}.";
      }
      {
        assertion =
          lib.all (zone: validName zone && zone == lib.toLower zone && !((s.provider.zones or {}) ? ${zone})) (lib.attrNames s.dns.zones)
          && lib.all validName hostnames
          && lib.allUnique (map lib.toLower hostnames);
        message = "Invalid or duplicate DNS names in ${name}.";
      }
      {
        assertion = lib.all (d: !(hasUpstream d) || (servers d != [] && (d.nameservers != [] || via d != name))) specs && lib.all hasUpstream (lib.attrValues s.dns.zones);
        message = "Set explicit nameservers or a different upstream for DNS in ${name}. The resolved stub fallback needs both UDP and TCP.";
      }
    ];
in {
  inherit serverName serverPath serverAddress augment profiles proxies proxyNames validName links;
  # The resolver of a host namespace can know servers that evaluation does
  # not see, such as those of the uplinks.
  forwards = name: domain: spaces ? ${name} && (spaces.${name}.host || hasUpstream (rule domain spaces.${name}.dns));
  hostService = name:
    lib.mkIf config.services.resolved.enable (let
      resolvers = ["${resolverUnit name}.service" "idr-network-dns.service"];
    in {
      wants = resolvers;
      after = resolvers;
    });
  proxyService = name: lib.mkIf (private ? ${name}) (service name {net.onResolversChange = "none";});
  dnsConfig = lib.mkIf (physical.separateHosts || declarations != [] || cfg.providers != {}) {
    assertions =
      [
        {
          assertion = validTargets && lib.allUnique (map (t: t.listen) targets);
          message = "DNS forwarding needs known namespaces, numeric server addresses and distinct local endpoints.";
        }
      ]
      ++ lib.concatLists (lib.mapAttrsToList validate clients)
      ++ lib.mapAttrsToList (unit: e: let
        serviceUnit = config.systemd.services.${unit};
        properties = serviceUnit.serviceConfig;
      in {
        assertion =
          if e.net.onResolversChange == "restart"
          then !serviceUnit.reloadIfChanged
          else e.net.onResolversChange != "reload" || toString (properties.ExecReload or "") != "" || (properties.Type or "") == "notify-reload";
        message = "idr.network.onResolversChange on ${unit} needs a reload command for reload and reloadIfChanged = false for restart.";
      })
      entries;
    systemd.tmpfiles.rules =
      ["d /run/nscd 0755 - - -" "d /run/idr-network-resolv 0755 root root -"]
      ++ lib.optional config.services.resolved.enable "f /run/idr-network-resolv/stub-resolv.conf 0644 root root -";
    environment.etc =
      {
        "idr-network/Corefile".source = corefile;
        # A file bind follows /etc/hosts to a generation-specific store
        # path. Bind the directory instead so switches update its contents.
        hosts.target = "idr-network/views/root/hosts";
        idr-network-hosts = {
          target = "hosts";
          source = "/etc/idr-network/views/root/hosts";
        };
        "idr-network/views/physical/hosts" = lib.mkIf physical.separateHosts {
          source = mergeHosts "physical" config.environment.etc.hosts.source;
        };
        # Each resolved sees the same directory view as its clients. The
        # delegate follows the route to CoreDNS across veth replacements.
        "systemd/dns-delegate.d/idr-network.dns-delegate" = lib.mkIf (delegates != {}) {
          source = "/etc/idr-network/views/root/idr-network.dns-delegate";
        };
        "idr-network/views/root/idr-network.dns-delegate" = lib.mkIf (delegates != {}) {
          source = delegates.root or "/dev/null";
        };
        "idr-network/views/physical/idr-network.dns-delegate" = lib.mkIf (physical.separateHosts && delegates != {}) {
          source = delegates.physical or "/dev/null";
        };
      }
      // lib.mapAttrs' (name: s:
        lib.nameValuePair "idr-network/views/${name}/hosts" {
          source = mergeHosts name (
            if hasUpstream s.dns
            then config.environment.etc.hosts.source
            else hosts
          );
        })
      private
      // lib.mapAttrs' (name: source: lib.nameValuePair "idr-network/resolv/${name}" {inherit source;}) resolverFiles;
    networking.hosts =
      lib.mkIf (clients ? root) (lib.zipAttrsWith (_: lib.concatLists)
        (lib.mapAttrsToList (_: l: lib.genAttrs l.ips (_: l.names)) (links "root")));
    systemd.services =
      lib.concatMapAttrs (name: _: lib.mapAttrs (_: service name) (clientsFor name)) private
      // lib.optionalAttrs config.services.nscd.enable {nscd.serviceConfig.RuntimeDirectoryPreserve = true;}
      // lib.optionalAttrs config.services.resolved.enable (lib.mapAttrs' (name: _:
        lib.nameValuePair (resolverUnit name) {
          reloadTriggers = lib.optional (delegates ? ${name}) delegates.${name};
        }) (lib.filterAttrs (_: s: s.host) spaces))
      // {
        "idr-network-resolv@" = {
          description = "Install resolver files for %i";
          reloadTriggers = [resolverFile];
          unitConfig = {
            StopWhenUnneeded = true;
            # A switch that changes the template can start an old instance again.
            ConditionPathExists = "/etc/idr-network/resolv/%i.conf";
          };
          requires = ["systemd-tmpfiles-setup.service"];
          after = ["systemd-tmpfiles-setup.service"];
          serviceConfig = hardening.local {
            Type = "oneshot";
            RemainAfterExit = true;
            # Clients keep a bind mount of this inode. Let systemd open it
            # for writing even when its mode is 0444.
            UMask = "0022";
            StandardInput = "file:/etc/idr-network/resolv/%i.conf";
            StandardOutput = "truncate:/run/idr-network-resolv/%i.conf";
            StandardError = "journal";
            ExecStart = "${pkgs.coreutils}/bin/cat";
            ExecReload = "${pkgs.coreutils}/bin/cat";
          };
        };
        # A deployment starts reloads one by one, in the order of the units'
        # names, and that of a client can resolve a new name. A running
        # resolver therefore loads its zones before all of them.
        idr-network-dns-zones = {
          description = "Load a deployment's zones into the running resolver";
          enable = active != {};
          wantedBy = lib.optionals (active != {}) ["multi-user.target" "sysinit-reactivation.target"];
          wants = ["idr-network-prepare.service"];
          after = ["idr-network-prepare.service" "systemd-tmpfiles-setup.service"];
          before = ["idr-network-dns.service" "sysinit-reactivation.target"];
          restartTriggers = [corefile];
          serviceConfig = hardening.local {
            Type = "oneshot";
            DynamicUser = false;
            RemainAfterExit = true;
            # The resolver's jobs would otherwise wait for this unit to start.
            ExecStart = "${systemctl} --job-mode=ignore-dependencies try-reload-or-restart idr-network-dns.service";
          };
        };
        idr-network-dns = {
          description = "Resolve names in each IDR namespace";
          environment.LD_LIBRARY_PATH = lib.mkDefault "${userNss}";
          after = ["idr-network-prepare.service" "systemd-tmpfiles-setup.service"];
          wants = ["idr-network-prepare.service"];
          enable = active != {};
          # A changed resolver must start before rolling restarts. Otherwise
          # systemd waits for all its clients to stop, while each replica
          # waits for the previous one to be ready again.
          wantedBy = lib.optionals (active != {}) ["multi-user.target" "sysinit-reactivation.target"];
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig = hardening.network {
            # The Corefile's startup hook tells once CoreDNS serves it and no
            # longer the previous one. With a wrong one, CoreDNS goes on with
            # the previous one, and the reload fails at the time limit.
            Type = "notify-reload";
            NotifyAccess = "all";
            TimeoutStartSec = "30s";
            ExecStart = "${lib.getExe pkgs.coredns} -conf=/etc/idr-network/Corefile";
            ExecReload = lib.mkAfter ["${systemdNotify} --reloading" "${pkgs.coreutils}/bin/kill -USR1 $MAINPID"];
            Restart = "on-failure";
            RestartSec = "5s";
            NetworkNamespacePath = serverPath;
            InaccessiblePaths = ["/run/nscd"];
            AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
          };
        };
      };
  };
}
