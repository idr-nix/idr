{
  lib,
  config,
  pkgs,
  utils,
  spaces,
  entries,
  declarations,
  resolve,
  pkg,
  dns,
  top,
  ...
}: let
  physical = config.idr.network.physical.units;
  hash = s: builtins.hashString "sha256" s;
  loopback = host: let
    byte = offset: lib.fromHexString (builtins.substring offset 2 (hash host));
  in "127.${toString (1 + lib.mod (byte 0) 253)}.${toString (byte 2)}.${toString (byte 4)}";
  published = src: dst: key: p: let
    transparent = p.host != null;
    unitName = parts: "idr-network-proxy-${builtins.substring 0 16 (hash (builtins.toJSON parts))}";
    # NixOS skips changes to active socket units. Replace the unit when
    # its binding or the access group of a Unix socket changes.
    name = unitName [src dst key p.proto listener p.listenGroup];
    port = toString p.port;
    address =
      if transparent
      then loopback p.host
      else null;
    # Established UDP flows keep their original DNAT mapping across a
    # switch. Keep the listener stable when the proxy moves or is renamed.
    listenerKey =
      if transparent && p.proto == "udp"
      then builtins.toJSON [src p.host p.port]
      # Preserve the original TCP port seed independently of the listener.
      else unitName [src dst key];
    proxyPort = 10000 + lib.mod (lib.fromHexString (builtins.substring 0 4 (hash listenerKey))) 20000;
    target =
      if transparent
      then "${p.host}:${port}"
      else p.target;
    listener =
      if transparent
      then "${address}:${toString proxyPort}"
      else p.listen;
  in {
    inherit name src dst address proxyPort target listener;
    inherit (p) listenGroup targetGroup;
    complete =
      if transparent
      then p.port != null && p.listen == null && p.target == null
      else p.port == null && p.listen != null && p.target != null;
    inherit (p) proto host port maxConnections idleSeconds;
  };
  fromLinks = name: links:
    lib.concatLists (lib.mapAttrsToList (peer: l:
      lib.mapAttrsToList (key: p:
        if p.listenOnPeer
        then published (resolve peer) name key p
        else published name (resolve peer) key p)
      (lib.filterAttrs (_: p: p.enable) l.proxies))
    links);
  # Reserve unit names before systemd evaluates enable. Only the
  # effective links can create sockets, redirects and host entries.
  proxyNames = dns.proxyNames ++ map (p: p.name) (lib.concatMap (n: fromLinks n.namespace n.links) declarations);
  proxies = dns.proxies ++ lib.concatLists (lib.mapAttrsToList (name: s: fromLinks name s.links) spaces);
  transparent = lib.filter (p: p.host != null) proxies;
  bySource = lib.groupBy (p: p.src) (lib.filter enabled transparent);
  redirects = lib.mapAttrs (_: map (p: {inherit (p) address port proxyPort proto;})) bySource;
  hosts = lib.mapAttrs (_: ps: lib.mapAttrs (_: list: lib.unique (map (p: p.host) list)) (lib.groupBy (p: p.address) ps)) bySource;
  sockets = lib.listToAttrs (map (p: lib.nameValuePair p.name p) proxies);
  consumers = lib.groupBy (key: entries.${key}.net.namespace) (lib.attrNames entries);
  endpoint = raw: builtins.match "([^[:space:]]+):([1-9][0-9]{0,4})" raw;
  validEndpoint = listener: raw: let
    result = endpoint raw;
    host = lib.head result;
  in
    result
    != null
    && lib.toInt (lib.last result) <= 65535
    && (
      top.idr-lib.isIPv4 host
      || (lib.hasPrefix "[" host && lib.hasSuffix "]" host && top.idr-lib.isIPv6 (lib.removeSuffix "]" (lib.removePrefix "[" host)))
      || (!listener && dns.validName host)
    );
  valid = p: let
    side = listener: s: group:
      if lib.hasPrefix "/" s
      then p.proto == "tcp" && builtins.stringLength s < 108 && builtins.match "/[^[:cntrl:]%]+" s != null
      else group == null && validEndpoint listener s;
  in
    (p.complete or true)
    && p.listener != null
    && p.target != null
    && (p.host == null || (dns.validName p.host && !top.idr-lib.isIPv4 p.host))
    && side true p.listener (p.listenGroup or null)
    && side false p.target (p.targetGroup or null);
  enabled = p: (p.enabled or true) && (spaces.${p.src}.provider.enabled or true) && (spaces.${p.dst}.provider.enabled or true);
  # Compare IPv4 and mapped IPv6 in the same address space. A dual-stack
  # wildcard also owns every IPv4 socket on its port.
  socketAddress = host: let
    literal = lib.removeSuffix "]" (lib.removePrefix "[" host);
    parts = lib.splitString ":" literal;
    tail = lib.last parts;
    bytes = map lib.toInt (lib.splitString "." tail);
    group = i: lib.toHexString (256 * builtins.elemAt bytes i + builtins.elemAt bytes (i + 1));
    prefix =
      if lib.length parts == 1
      then ["" "" "ffff"]
      else lib.init parts;
    address =
      if lib.hasInfix "." tail
      then lib.concatStringsSep ":" (prefix ++ [(group 0) (group 2)])
      else literal;
  in
    map lib.fromHexString (lib.splitString ":" (lib.network.ipv6.fromString address).address);
  listeners = lib.partition (p: lib.hasPrefix "/" p.listener) (lib.filter (p: valid p && enabled p) proxies);
  internet = lib.groupBy (p: builtins.toJSON [p.src p.proto (lib.last (endpoint p.listener))]) listeners.wrong;
  distinct = group: let
    addresses = map (p: socketAddress (lib.head (endpoint p.listener))) group;
    v4 = lib.filter (a: lib.take 6 a == [0 0 0 0 0 65535]) addresses;
  in
    lib.length group
    == 1
    || (
      lib.allUnique addresses
      && !(lib.elem (socketAddress "[::]") addresses)
      && (lib.length v4 < 2 || !(lib.elem (socketAddress "0.0.0.0") v4))
    );
  unit = name: p: let
    namespace = key:
      if key == dns.serverName
      then dns.serverPath
      else if key == "root"
      then null
      else spaces.${key}.path;
    unix = lib.hasPrefix "/" p.listener;
    group = p.listenGroup or null;
    udp = p.proto == "udp";
    parts = endpoint p.target;
    hostname = lib.removeSuffix "]" (lib.removePrefix "[" (lib.head parts));
    limit = toString p.maxConnections;
    idle = toString p.idleSeconds;
    clients =
      if p.src == dns.serverName
      then ["idr-network-dns.service"]
      else map (key: "${key}.service") (lib.filter (key: !lib.hasSuffix "@" key) (consumers.${p.src} or []));
    destination =
      if lib.hasPrefix "[" p.target
      then "${hostname}:${lib.last parts}"
      else p.target;
    command =
      if udp
      then utils.escapeSystemdExecArgs [(lib.getExe pkg) "udp" hostname (lib.last parts) idle limit "/run/${name}/stats.json"]
      else utils.escapeSystemdExecArgs ["${config.systemd.package}/lib/systemd/systemd-socket-proxyd" "--connections-max=${limit}" "--exit-idle-time=${idle}s" destination];
  in
    top.idr-lib.mkSocketProxy {
      inherit command;
      protocol = p.proto;
      before = clients;
      unit = name;
      description = "Proxy ${p.proto} from ${p.src} to ${p.dst}";
      listen = [p.listener];
      listenNamespace =
        if unix
        then null
        else namespace p.src;
      connectNamespace = namespace p.dst;
      socket = {
        enable = enabled p;
        # Pull the socket into each client's start transaction without
        # changing the unit file of an already running client.
        wantedBy = lib.optionals (enabled p) (["multi-user.target"] ++ clients);
        wants = ["idr-network-prepare.service"];
        after = ["idr-network-prepare.service"];
        # Device addresses may arrive after the socket starts.
        socketConfig =
          if !unix
          then {FreeBind = true;}
          else {
            SocketMode =
              if group == null
              then "0600"
              else "0660";
            SocketGroup =
              if group == null
              then "root"
              else group;
            RemoveOnStop = true;
          };
      };
      serviceConfig =
        {IPAccounting = true;}
        // lib.optionalAttrs udp {
          RuntimeDirectory = name;
          # Each client takes a descriptor, up to maxConnections.
          LimitNOFILE = "infinity";
        }
        // lib.optionalAttrs ((p.targetGroup or null) != null) {SupplementaryGroups = [p.targetGroup];};
    };
  built = lib.mapAttrs unit (lib.filterAttrs (_: p: valid p && spaces ? ${p.dst} && (spaces ? ${p.src} || p.src == dns.serverName)) sockets);
in {
  labels = lib.mapAttrs (_: p: "${p.src}/${p.proto}/${p.listener}") (lib.filterAttrs (_: enabled) sockets);
  inherit redirects proxyNames;
  proxyConfig = {
    assertions = [
      {
        assertion = lib.all valid proxies;
        message = "Each network proxy needs an address:port listener and target, Unix stream paths, or a nonnumeric hostname and port for transparent forwarding.";
      }
      {
        assertion = lib.all (p: p.target == null || !(lib.any (dir: lib.hasPrefix dir p.target) ["/tmp/" "/var/tmp/" "/home/" "/root/" "/run/user/"])) proxies;
        message = "The proxy sandbox hides temporary and home directories. Use a Unix socket under /run outside /run/user.";
      }
      {
        assertion =
          lib.allUnique (map (p: p.listener) listeners.right)
          && lib.all distinct (lib.attrValues internet)
          && lib.allUnique (map (p: p.name) proxies);
        message = "Two network proxies share a listening socket.";
      }
      {
        assertion = lib.allUnique (map (p: [p.src (lib.toLower p.host) p.port p.proto]) transparent);
        message = "Two transparent network proxies claim the same host and port.";
      }
      {
        assertion = lib.all (group: lib.all (ns: lib.length ns == 1) (lib.attrValues group)) (lib.attrValues hosts);
        message = "Transparent proxies require distinct loopback addresses.";
      }
    ];
    networking.hosts = hosts.root or {};
    # The final file also includes extraHosts and external hostFiles.
    system.checks = lib.optional (hosts ? root) (pkgs.runCommand "idr-network-root-proxy-hosts" {} ''
      ${lib.getExe pkgs.buildPackages.gawk} '
        BEGIN {
          ${lib.concatStringsSep "\n" (lib.mapAttrsToList (ip: names: ''expected["${lib.toLower (lib.head names)}"] = "${ip}"'') hosts.root)}
        }
        {
          sub(/#.*/, "")
          for (i = 2; i <= NF; i++) {
            host = tolower($i)
            if (!(host in expected)) continue
            if ($1 != expected[host]) {
              print "Root transparent proxy for", host, "conflicts with /etc/hosts address", $1
              failed = 1
            }
            seen[host] = 1
          }
        }
        END {
          for (host in expected)
            if (!(host in seen)) {
              print "Missing root transparent proxy in /etc/hosts:", host
              failed = 1
            }
          exit failed
        }
      ' ${config.environment.etc.hosts.source}
      touch "$out"
    '');
    idr.network.proxyHosts = lib.mkMerge ([hosts]
      ++ map (n: {
        ${n.namespace} = n.proxyHosts or {};
      })
      declarations);
    idr.network.activeProxies = map (p: let
      listen = endpoint p.listener;
      host = lib.head listen;
    in {
      inherit (p) src dst target proto;
      local =
        if lib.hasPrefix "/" p.listener
        then null
        else {
          host =
            if p.host != null
            then p.host
            else lib.removeSuffix "]" (lib.removePrefix "[" host);
          ports = [
            {
              inherit (p) proto;
              port =
                if p.host != null
                then p.port
                else lib.toInt (lib.last listen);
            }
          ];
        };
    }) (lib.filter (p: valid p && enabled p) proxies);
    systemd.sockets = lib.mapAttrs (_: u: u.socket) built;
    systemd.services = lib.genAttrs proxyNames (name: {...}:
      if !(built ? ${name})
      then {enable = false;}
      else let
        dst = sockets.${name}.dst;
        service = built.${name}.service;
      in
        if dst == "physical"
        then physical.client service
        else lib.mkMerge [service (dns.proxyService dst)]);
  };
}
