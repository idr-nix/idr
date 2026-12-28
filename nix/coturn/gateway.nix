# A TURN and STUN gateway: coturn in a mesh workload, between the internet and
# the mesh, or with idr.mesh.enable off in another private network namespace.
# Every change but certificates and the user database starts a new coturn, a
# generation that takes new traffic while the ones that it replaces keep their
# allocations until these end.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) hardening ip isSecret;
  inherit (top.idr-lib.types) portRule unicastAddress;
  cfg = config.idr.coturn;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  mesh = config.idr.mesh;
  inMesh = mesh.enable;

  # The service manager names the unit after the service's full name.
  directory = dirOf config.configData."coturn.json".path;
  unit = baseNameOf directory;
  runtimeDirectory = "idr-coturn-${unit}";
  stateDirectory = "idr-coturn-${unit}";

  secretType = top.idr-lib.types.settingsSecret;
  item = types.oneOf [types.int types.str secretType];
  value = types.either (types.oneOf [types.bool item]) (types.listOf item);

  # With userdbPassword, the PostgreSQL connection string is a secret that
  # a generator makes at run time.
  settings =
    cfg.settings
    // lib.optionalAttrs (cfg.userdbPassword != null) {
      psql-userdb = config.idr.secrets.coturn-psql-userdb;
    };
  get = key: default: settings.${key} or default;
  set = key: (settings.${key} or false) == true;
  valuesOf = entry:
    if entry == false
    then []
    else lib.toList entry;
  # Settings whose value is a file, which a secret gives as its path.
  fileKeys = ["cert" "pkey" "dh-file" "CA-file"];
  # What the module sets in each generation's configuration, or what it does
  # not support.
  owned =
    [
      "listening-ip"
      "relay-ip"
      "external-ip"
      "listening-device"
      "relay-device"
      "pidfile"
      "log-file"
      "syslog"
      "no-stdout-log"
      "simple-log"
      "daemon"
      "prometheus"
      "prometheus-port"
      "prometheus-address"
      "cli-ip"
      "cli-port"
      "web-admin"
      "web-admin-ip"
      "web-admin-port"
      "web-admin-listen-on-workers"
      "proc-user"
      "proc-group"
      "drain-min-allocations"
      "multiplex-peer"
      "multiplex-peer-port"
      "rfc5780"
      "alt-listening-port"
      "alt-tls-listening-port"
      "aux-server"
      "udp-self-balance"
      "keep-address-family"
      "prometheus-path"
      "prometheus-tls"
      "prometheus-cert"
      "prometheus-key"
      "tcp-proxy-port"
    ]
    ++ lib.optionals (cfg.database != null) ["userdb" "psql-userdb" "mysql-userdb" "mongo-userdb" "redis-userdb"];
  refused = lib.filter (key: settings ? ${key}) owned;

  # coturn can ignore a malformed user and then default to anonymous access.
  # Select the mechanism explicitly whenever we supply credentials.
  staticUsers = valuesOf (settings.user or []);
  staticSecrets = valuesOf (settings.static-auth-secret or []);
  longTerm = set "lt-cred-mech" || (staticUsers != [] && !(set "no-auth"));
  rest = set "use-auth-secret" || staticSecrets != [];

  hasCertificate = settings ? cert;
  listeners = {
    udp =
      if set "no-udp"
      then null
      else get "listening-port" 3478;
    tcp =
      if set "no-tcp"
      then null
      else get "listening-port" 3478;
    tls =
      if set "no-tls" || !hasCertificate
      then null
      else get "tls-listening-port" 5349;
    dtls =
      if hasCertificate && set "dtls"
      then get "tls-listening-port" 5349
      else null;
  };
  listenerRules = lib.concatMapAttrs (kind: port:
    lib.optionalAttrs (port != null) {
      "coturn-${kind}" = {
        proto =
          if kind == "udp" || kind == "dtls"
          then "udp"
          else "tcp";
        inherit port;
      };
    })
  listeners;
  listenerEntries = lib.attrValues listenerRules;
  listenerPorts = lib.unique (map (entry: entry.port) listenerEntries);
  hasPublicSources = cfg.public.sources != [];
  stunOnly = set "stun-only";
  relayPorts = {
    from = get "min-port" 20000;
    to = get "max-port" 29999;
  };
  relayEntries = lib.optionals (!stunOnly) (
    lib.optional (!(set "no-udp-relay")) {
      proto = "udp";
      port = relayPorts;
    }
    ++ lib.optional (!(set "no-tcp-relay")) {
      proto = "tcp";
      port = relayPorts;
    }
  );
  privateRelay = cfg.relay == "private";
  localRelay = cfg.relay == "local";
  privateListenerEntries = lib.optionals cfg.privateListeners listenerEntries;
  privateRelayEntries = lib.optionals privateRelay relayEntries;
  privateAllowed = map (network: let bounds = ip.bounds network; in "${bounds.first}-${bounds.last}") cfg.privatePeers;
  deniedAll = ["0.0.0.0-255.255.255.255" "::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"];
  privateFamilies = lib.filter (family: family.addresses != []) (map (family: let
    matches = address: (lib.hasInfix ":" address) == (family == "ip6");
  in {
    inherit family;
    addresses = lib.filter matches cfg.privateAddresses;
    peers = lib.filter matches cfg.privatePeers;
  }) ["ip" "ip6"]);
  nftPorts = port:
    if lib.isInt port
    then toString port
    else "${toString port.from}-${toString port.to}";
  nftSet = values: "{ ${lib.concatStringsSep ", " values} }";
  nftChain = name: rules: ''
    chain ${name} {
      ${lib.concatStringsSep "\n  " rules}
    }
  '';
  # The private side may use the configured listener and relay ports. Match
  # the original listener port after the switch DNATs it to a generation.
  privateFirewall =
    nftChain "input" (["type filter hook input priority filter; policy accept;" ''iifname "lo" accept'']
      ++ map (net: "${net.family} daddr ${nftSet net.addresses} jump input_${net.family}") privateFamilies)
    + lib.concatMapStrings (net:
      nftChain "input_${net.family}" (
        lib.concatMap (peer: map (entry: "${net.family} saddr ${peer} ${entry.proto} dport ${nftPorts entry.port} accept") privateRelayEntries) net.peers
        ++ map (entry: "${entry.proto} dport ${nftPorts entry.port} drop") privateRelayEntries
        ++ ["ct state established,related accept"]
        # A relay sending first over an IPv6 LAN needs on-link Neighbor Discovery.
        ++ lib.optional (net.family == "ip6") "ip6 hoplimit 255 icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } accept"
        ++ map (entry: "meta l4proto ${entry.proto} ct original proto-dst ${nftPorts entry.port} accept") privateListenerEntries
        ++ ["drop"]
      ))
    privateFamilies
    + lib.optionalString privateRelay (
      nftChain "output" (["type filter hook output priority filter; policy accept;"]
        ++ lib.concatMap (net: map (entry: "${net.family} saddr ${nftSet net.addresses} ${entry.proto} sport ${nftPorts entry.port} jump relay_${net.family}") privateRelayEntries) privateFamilies)
      + lib.concatMapStrings (net: nftChain "relay_${net.family}" (map (peer: "${net.family} daddr ${peer} return") net.peers ++ ["drop"])) privateFamilies
    );
  # A relay reaches the relays beside it, not the workload's other ports,
  # which coturn's peer lists cannot tell apart.
  localFirewall = nftChain "output" (["type filter hook output priority filter; policy accept;"]
    ++ lib.concatMap (entry: [
      "${entry.proto} sport ${nftPorts entry.port} fib daddr type local ${entry.proto} dport ${nftPorts entry.port} accept"
      "${entry.proto} sport ${nftPorts entry.port} drop"
    ])
    relayEntries);
  slotWidth = 8;
  slotRange = {
    inherit (cfg.slotPorts) from;
    to = cfg.slotPorts.from + slotWidth * cfg.slots - 1;
  };
  overlaps = a: b: a.from <= b.to && b.from <= a.to;
  single = port: {
    from = port;
    to = port;
  };

  # A mesh service's addresses, in coturn's range notation.
  meshRange = id: let
    groups = lib.concatMapStringsSep ":" (offset: builtins.substring offset 4 id) [0 4 8];
    base = "${mesh.ipv6Prefix}:${groups}";
  in "${base}::-${base}:ffff:ffff";

  # Each setting as lines of the configuration: a flag, a value, or a
  # secret, whose content or path the supervisor puts in at run time.
  secretName = secret: "s-${builtins.substring 0 16 (builtins.hashString "sha256" (toString secret.path))}";
  line = key: entry:
    if !(isSecret entry)
    then {
      inherit key;
      value = toString entry;
    }
    else if lib.elem key fileKeys
    then {
      inherit key;
      secretFile = secretName entry;
    }
    else {
      inherit key;
      secret = secretName entry;
    };
  lines = lib.concatLists (lib.mapAttrsToList (key: entry:
      if entry == true
      then [{inherit key;}]
      else map (line key) (valuesOf entry))
    (settings
      // lib.optionalAttrs longTerm {lt-cred-mech = true;}
      // lib.optionalAttrs rest {use-auth-secret = true;}));
  settingSecrets = lib.filter isSecret (lib.concatMap lib.toList (lib.attrValues settings));
  fileEntries = key: lib.toList (settings.${key} or []);
  # Machine files can change independently of a deployment or secret reload.
  watchedFiles = lib.unique (map (entry: toString entry.path) (lib.filter
    (entry: isSecret entry && entry ? source && top.idr-lib.isFileSource entry.source && !lib.hasPrefix builtins.storeDir (toString entry.path))
    (lib.concatMap fileEntries fileKeys)));
  renewal =
    if watchedFiles == []
    then null
    else "renewal";
  plainFiles = lib.filter (key: lib.any (entry: !(isSecret entry)) (fileEntries key)) fileKeys;

  # Issuers can still produce credentials for a day after the first gateway
  # changes. Keep another day of margin for the deployment and clock skew.
  database = lib.mapNullable (db:
    db
    // {
      secrets = lib.mapAttrs (_: lib.concatMap (top.idr-lib.passwordOverlapFor (db.maxCredentialLifetime + 172800))) db.secrets;
    })
  cfg.database;
  databaseSecrets = lib.optionals (database != null) (
    lib.concatLists (lib.attrValues database.secrets)
    ++ lib.concatMap lib.attrValues (lib.attrValues database.users)
    ++ map (key: key.key) (lib.attrValues database.oauthKeys)
  );
  references = lib.unique (settingSecrets ++ databaseSecrets);
  databaseData =
    if database == null
    then null
    else {
      secrets = lib.concatLists (lib.mapAttrsToList (realm:
        map (secret: {
          inherit realm;
          secret = secretName secret;
        }))
      database.secrets);
      users = lib.concatLists (lib.mapAttrsToList (realm: users:
        lib.mapAttrsToList (name: secret: {
          inherit realm name;
          secret = secretName secret;
        })
        users)
      database.users);
      realmOptions = lib.concatLists (lib.mapAttrsToList (realm: options:
        lib.mapAttrsToList (option: value: {
          inherit realm option value;
        }) (lib.filterAttrs (_: value: value != null) options))
      database.realmOptions);
      allowedPeerIps = lib.concatLists (lib.mapAttrsToList (realm: map (range: {inherit realm range;})) database.allowedPeerIps);
      deniedPeerIps = lib.concatLists (lib.mapAttrsToList (realm: map (range: {inherit realm range;})) database.deniedPeerIps);
      origins = lib.mapAttrsToList (origin: realm: {inherit origin realm;}) database.origins;
      oauthKeys =
        lib.mapAttrsToList (kid: key: {
          inherit kid;
          inherit (key) realm lifetime algorithm timestamp;
          secret = secretName key.key;
        })
        database.oauthKeys;
    };

  data = {
    inherit (cfg) slots drainLimit privateAddresses privateListeners;
    mesh = inMesh;
    # The supervisor needs an address for relay-ip even when stun-only
    # disables allocations. The workload's own address needs no uplink.
    relay =
      if cfg.relay != null
      then cfg.relay
      else if inMesh
      then "mesh"
      else "local";
    inherit listeners;
    public = cfg.public.enable;
    slotPorts = cfg.slotPorts.from;
    maxLifetime = lib.toIntBase10 (toString (get "max-allocate-lifetime" 3600));
    cli = set "cli";
    prometheusPath = "/metrics";
    # Whether a STUN Binding request without credentials shows that a new
    # generation listens.
    stunProbe = !(set "no-stun" || set "secure-stun");
    settings = lines;
    # Older supervisors require this list of unstaged paths on reload.
    files = [];
    database = databaseData;
    turnserver = lib.getExe' cfg.package "turnserver";
    schema = "${cfg.package}/share/turnserver/schema.sql";
    databaseFile = "/var/lib/${stateDirectory}/turndb.sqlite";
    metricsFile = "/run/${runtimeDirectory}/metrics.prom";
    inherit unit;
  };

  # The gateway's program, with the tools that it calls. One that gives way to
  # a new version of itself finds that by its own path.
  program =
    pkgs.runCommand "idr-coturn" {
      nativeBuildInputs = [pkgs.makeWrapper];
      meta.mainProgram = "idr-coturn";
    } ''
      makeWrapper ${lib.getExe (pkgs.callPackage ./supervisor {})} $out/bin/idr-coturn \
        --set IDR_COTURN_PROGRAM $out/bin/idr-coturn \
        --prefix PATH : ${lib.makeBinPath [pkgs.util-linux pkgs.iproute2 pkgs.nftables pkgs.conntrack-tools systemdPackage pkgs.sqlite]}
    '';
  supervisor = lib.getExe program;

  # Alerts on the gateway's metrics. Each names the gateway's source: the
  # gateways of other services write the same metrics to the same tenant.
  own = "source=${builtins.toJSON unit}";
  alerts = {
    IdrCoturnSlotsLow = {
      expr = "idr_coturn_slots_free{${own}} == 0";
      for = "5m";
      annotations.summary = "Every slot of the TURN gateway {{ $labels.source }} on {{ $labels.machine }} is taken: its next change stops the oldest draining generation with its allocations.";
    };
    IdrCoturnDrainLong = {
      expr = "idr_coturn_oldest_drain_seconds{${own}} > 86400";
      annotations.summary = "A replaced generation of the TURN gateway {{ $labels.source }} on {{ $labels.machine }} has drained for a day.";
    };
    IdrCoturnForcedStop = {
      expr = "increase(idr_coturn_forced_stops_total{${own}}[1h]) > 0";
      annotations.summary = "The TURN gateway {{ $labels.source }} on {{ $labels.machine }} stopped a draining generation with its allocations, for want of a slot.";
    };
    IdrCoturnProblem = {
      expr = "idr_coturn_problem{${own}} == 1";
      for = "10m";
      annotations.summary = "The TURN gateway {{ $labels.source }} on {{ $labels.machine }} cannot apply its configuration.";
    };
    IdrCoturnStatusStale = {
      expr = "time() - idr_coturn_status_timestamp_seconds{${own}} > 120";
      for = "5m";
      annotations.summary = "The TURN gateway {{ $labels.source }} on {{ $labels.machine }} has not written its metrics for two minutes.";
    };
  };
in {
  _class = "service";
  key = toString ./gateway.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (top.idr-lib.blockSecretRotation "Coturn on ${unit} needs overlapping REST secrets. Use database.secrets for generated credentials or stage static-auth-secret changes manually."
      (staticSecrets
        ++ lib.optionals (cfg.database != null)
        (lib.filter (s: !top.idr-lib.rotatingPassword s) (lib.concatLists (lib.attrValues cfg.database.secrets)))))
  ];

  options.idr.coturn = {
    package = mkOption {
      type = types.package;
      default = top.self.packages.${system}.coturn;
      defaultText = "idr's coturn package";
      description = "coturn package. idr's build relays to explicitly allowed unique-local peers, which mesh mode needs, and keeps generations off each other's TCP relay ports.";
    };

    relay = mkOption {
      type = types.nullOr (types.enum ["internet" "mesh" "private" "local"]);
      default = null;
      description = ''
        Relay mode, required unless `settings.stun-only` is true.
        `"internet"` publishes the relay ports on the host's public addresses,
        including for clients that allocate over the mesh. `"mesh"` relays to
        the services in `relayTo` from the gateway's mesh IPv6 address.
        `"private"` relays to the networks in `privatePeers` from the workload's
        `privateAddresses`. `"local"` relays between the gateway's own
        clients, from an IPv6 address that only the gateway reaches. Outside
        the mesh, use `"local"` or `"private"`.
      '';
    };

    relayTo = mkOption {
      type = types.listOf (types.strMatching "[0-9a-f]{12}");
      default = [];
      example = ["5f0000000001"];
      description = ''
        With `relay = "mesh"`: the mesh services that relays may send to,
        each a peer in `idr.mesh.peers` of the gateway's cluster. Their addresses
        become `allowed-peer-ip`, and they may send to the gateway's relay ports.
        Each peer opens its own media ports to the gateway in its `inbound`.
      '';
    };

    privateAddresses = mkOption {
      type = types.listOf unicastAddress;
      default = [];
      example = ["10.80.0.10" "fdad:40::10"];
      description = "Assigned addresses of this workload on the private network, such as its IPsec attachment addresses. Give bare IPv4 or IPv6 addresses.";
    };
    privateListeners = mkOption {
      type = types.bool;
      default = cfg.privateAddresses != [];
      defaultText = "true when privateAddresses are set";
      description = "Whether clients on the private network can allocate at privateAddresses.";
    };
    privatePeers = mkOption {
      type = types.listOf (types.addCheck types.str ip.isNetwork);
      default = [];
      example = ["10.81.2.0/24" "fdad:41::42"];
      description = "Addresses or CIDRs whose media may use a private relay: the bounds of its firewall, and its `allowed-peer-ip` by default. Each needs a privateAddresses entry of its address family.";
    };
    ipsecRules = mkOption {
      readOnly = true;
      type = types.attrsOf (types.listOf portRule);
      description = "IPsec attachment rules for the private listeners and relays, derived from their ports and protocols.";
    };

    public = {
      enable = mkOption {
        type = types.bool;
        default = hasPublicSources;
        defaultText = lib.literalMD "true when `public.sources` is nonempty";
        description = "Whether the host's addresses forward the listening ports to the gateway.";
      };
      sources = mkOption {
        type = types.listOf types.nonEmptyStr;
        default = [];
        example = ["203.0.113.0/24" "2001:db8::/32"];
        description = "Client addresses or networks allowed to reach the public listening ports.";
      };
    };

    settings = mkOption {
      type = types.attrsOf value;
      default = {};
      example = lib.literalExpression ''
        {
          realm = "turn.example.com";
          use-auth-secret = true;
          cert = config.idr.secrets.turn-tls;
          pkey = config.idr.secrets.turn-tls;
          total-quota = 1000;
        }
      '';
      description = ''
        coturn's turnserver.conf, by its option names: `true` for a flag, a
        list for an option given several times. Any value may be a runtime
        secret reference from `idr.secrets`, whose source is in
        `idr.secrets`: `cert`, `pkey`, `dh-file` and `CA-file` take only
        secrets, by their path, every other option its content. The gateway sets the
        addresses, the logs and Prometheus itself, and derives what it
        publishes and opens from the ports and listeners set here.
      '';
    };

    userdbPassword = mkOption {
      type = types.nullOr top.idr-lib.types.secret;
      default = null;
      description = ''
        Password of the PostgreSQL user that `settings.psql-userdb` connects
        as, given there as `keyword=value` pairs without the password. The
        gateway adds it at run time.
      '';
    };

    database = mkOption {
      type = types.nullOr (types.submodule {
        options = {
          maxCredentialLifetime = mkOption {
            type = types.ints.unsigned;
            default = 86400;
            description = "Longest lifetime in seconds of credentials signed by any REST issuer. The gateway retains the previous generated secret for this interval plus two days. This does not limit what an issuer can sign.";
          };
          secrets = mkOption {
            type = types.attrsOf (types.listOf secretType);
            default = {};
            example = lib.literalExpression ''{ "turn.example.com" = [config.idr.secrets.turn-app]; }'';
            description = "Shared secrets of the TURN REST API by realm, each a runtime secret reference; coturn accepts credentials made with any of them. They need `use-auth-secret`.";
          };
          users = mkOption {
            type = types.attrsOf (types.attrsOf secretType);
            default = {};
            example = lib.literalExpression ''{ "turn.example.com".alice = config.idr.secrets.turn-alice; }'';
            description = "Long-term users by realm and name, each with a runtime secret reference to the password. A user whose password is empty has no access. They need `lt-cred-mech`, without `use-auth-secret`.";
          };
          realmOptions = mkOption {
            type = types.attrsOf (types.submodule {
              options = lib.genAttrs ["max-bps" "total-quota" "user-quota"] (option:
                mkOption {
                  type = types.nullOr types.ints.unsigned;
                  default = null;
                  description = "The realm's `${option}`, which replaces the option of the same name for its sessions.";
                });
            });
            default = {};
            description = "Options of realms by realm.";
          };
          allowedPeerIps = mkOption {
            type = types.attrsOf (types.listOf types.nonEmptyStr);
            default = {};
            example = {"turn.example.com" = ["203.0.113.10-203.0.113.20"];};
            description = "Peer addresses or ranges (`<first>-<last>`) that the realm's sessions may relay to where `denied-peer-ip` or `deniedPeerIps` would refuse them, as `allowed-peer-ip`. The list is an exception to those and no limit: a peer that nothing denies stays reachable, as most are on an internet relay.";
          };
          deniedPeerIps = mkOption {
            type = types.attrsOf (types.listOf types.nonEmptyStr);
            default = {};
            description = "Peer addresses or ranges that the realm's sessions may not relay to, as `denied-peer-ip`.";
          };
          origins = mkOption {
            type = types.attrsOf types.nonEmptyStr;
            default = {};
            example = {"https://app.example.com" = "turn.example.com";};
            description = "The realm of sessions whose ORIGIN attribute is each origin.";
          };
          oauthKeys = mkOption {
            type = types.attrsOf (types.submodule {
              options = {
                key = mkOption {
                  type = secretType;
                  description = "Runtime secret reference to the base64 input keying material.";
                };
                realm = mkOption {
                  type = types.str;
                  default = "";
                  description = "Realm of the key.";
                };
                lifetime = mkOption {
                  type = types.ints.unsigned;
                  default = 0;
                  description = "Seconds for which the key is valid after `timestamp`; 0 for always.";
                };
                timestamp = mkOption {
                  type = types.ints.unsigned;
                  default = 0;
                  description = "When the key becomes valid, in seconds since the epoch.";
                };
                algorithm = mkOption {
                  type = types.enum ["A256GCM" "A128GCM"];
                  default = "A256GCM";
                  description = "Encryption of the tokens.";
                };
              };
            });
            default = {};
            description = "Keys for third-party authorization (RFC 7635) by key ID. They need `oauth`.";
          };
        };
      });
      default = null;
      description = ''
        The contents of coturn's user database, which the gateway keeps in its
        own SQLite database on each machine. A change applies to the running
        generations at once, without a new one. `null` leaves the database to
        `settings`, as `psql-userdb`, whose contents others keep.
      '';
    };

    slots = mkOption {
      type = top.idr-lib.types.atLeast 2;
      default = 8;
      description = ''
        coturn generations at a time: the current one and those that still
        have allocations. When all are taken and another is needed, the
        oldest one stops, with its allocations.
      '';
    };

    slotPorts.from = mkOption {
      type = types.port;
      default = 61000;
      description = "First of the ports that generations listen on inside the workload, 8 for each slot. They must not overlap the relay ports; the default is above the ports that the workload's own connections leave from.";
    };

    drainLimit = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      example = 86400;
      description = "Seconds after which a generation that was replaced stops, with the allocations that it still has; `null` waits until it has none.";
    };
  };

  config = {
    assertions = [
      {
        assertion = inMesh || !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "A coturn gateway outside the mesh needs a private network namespace: set idr.network.join.";
      }
      {
        assertion = inMesh || !lib.elem cfg.relay ["internet" "mesh"];
        message = "idr.coturn.relay = \"${toString cfg.relay}\" needs idr.mesh.enable.";
      }
      {
        assertion = cfg.userdbPassword == null || (lib.isString (cfg.settings.psql-userdb or null) && !lib.hasInfix "://" cfg.settings.psql-userdb);
        message = "idr.coturn.userdbPassword needs settings.psql-userdb as keyword=value pairs.";
      }
      {
        assertion = refused == [];
        message = "idr.coturn.settings must not set ${lib.concatStringsSep ", " refused}: the gateway sets them itself, or does not support them.";
      }
      {
        assertion = (set "lt-cred-mech" || rest || set "oauth") -> settings ? realm;
        message = "idr.coturn.settings needs realm for long-term credentials, the TURN REST API or oauth.";
      }
      {
        assertion = !(rest && (staticUsers != [] || (database != null && databaseData.users != [])));
        message = "With use-auth-secret, coturn checks only TURN REST API credentials: idr.coturn needs no users then.";
      }
      {
        assertion = rest || longTerm || set "no-auth" || stunOnly;
        message = "Without authentication, coturn relays for anyone. In idr.coturn.settings, set lt-cred-mech or use-auth-secret, or supply a user or static-auth-secret. Use no-auth for anonymous TURN or stun-only for STUN alone.";
      }
      {
        assertion = lib.all (entry: entry != true && (!lib.isString entry || lib.trim entry != "")) (staticUsers ++ staticSecrets);
        message = "Each user and static-auth-secret in idr.coturn.settings needs a nonempty value.";
      }
      {
        assertion = set "oauth" -> longTerm;
        message = "idr.coturn.settings.oauth needs lt-cred-mech: without it, coturn asks for no token.";
      }
      {
        assertion = database == null || databaseData.secrets == [] || rest;
        message = "idr.coturn.database.secrets need use-auth-secret in idr.coturn.settings.";
      }
      {
        assertion = database == null || lib.all (range: !lib.hasInfix "/" range) (lib.concatLists (lib.attrValues database.allowedPeerIps ++ lib.attrValues database.deniedPeerIps));
        message = "idr.coturn.database.allowedPeerIps and deniedPeerIps take addresses or `<first>-<last>` ranges, not CIDRs.";
      }
      # coturn allows what allowed-peer-ip lists before it reads a realm's
      # allowed peers, and denies what denied-peer-ip lists before it reads the
      # realm's denied ones. A private relay's firewall passes only privatePeers.
      {
        assertion = !(privateRelay && cfg.privatePeers != [] && database != null && databaseData.allowedPeerIps != [] && lib.all (range: lib.elem range (lib.toList (settings.allowed-peer-ip or []))) privateAllowed);
        message = "idr.coturn.settings.allowed-peer-ip allows all privatePeers to every realm, so database.allowedPeerIps cannot limit a realm: set allowed-peer-ip to [] or to the peers that every realm may use.";
      }
      {
        assertion = !(database != null && databaseData.deniedPeerIps != [] && lib.all (range: lib.elem range (lib.toList (settings.denied-peer-ip or []))) deniedAll);
        message = "idr.coturn.settings.denied-peer-ip denies every peer, as it does by default with a mesh or private relay, so database.deniedPeerIps cannot take effect: limit a private relay's realms with allowedPeerIps, and use a gateway for each set of mesh peers.";
      }
      {
        assertion = stunOnly || cfg.relay != null;
        message = ''Set idr.coturn.relay to "internet", "mesh", "private" or "local" for TURN, or set idr.coturn.settings.stun-only = true for STUN alone.'';
      }
      {
        assertion = cfg.relayTo == [] || cfg.relay == "mesh";
        message = "idr.coturn.relayTo needs relay = \"mesh\".";
      }
      {
        assertion = cfg.public.enable -> hasPublicSources;
        message = "idr.coturn.public.enable requires at least one client address or network in idr.coturn.public.sources.";
      }
      {
        assertion = (privateRelay || cfg.privateListeners) == (cfg.privateAddresses != []);
        message = "A private coturn listener or relay needs assigned privateAddresses, and privateAddresses need a listener or relay.";
      }
      {
        assertion = lib.allUnique (map ip.normalized cfg.privateAddresses);
        message = "Addresses in idr.coturn.privateAddresses must be distinct.";
      }
      {
        assertion = (privateRelay || cfg.privatePeers == []) && (!privateRelay || stunOnly || cfg.privatePeers != []);
        message = "A private coturn relay needs its allowed privatePeers, and privatePeers need a private relay.";
      }
      {
        assertion = lib.all (peer: lib.any (addr: (lib.hasInfix ":" peer) == (lib.hasInfix ":" addr)) cfg.privateAddresses) cfg.privatePeers;
        message = "Each family of idr.coturn.privatePeers needs an address of its family in privateAddresses.";
      }
      {
        assertion = inMesh -> lib.all (id: mesh.peers.${id}.psk != null && mesh.peers.${id}.etcd == null) cfg.relayTo;
        message = "Each service of idr.coturn.relayTo must be a peer in idr.mesh.peers of the gateway's own cluster.";
      }
      {
        assertion = listenerEntries != [];
        message = "idr.coturn.settings leaves coturn without a listener.";
      }
      {
        assertion = relayPorts.from <= relayPorts.to;
        message = "idr.coturn.settings.min-port must not be above max-port.";
      }
      {
        assertion = slotRange.to <= 65535 && !(overlaps slotRange relayPorts) && !(lib.any (port: overlaps slotRange (single port)) listenerPorts);
        message = "idr.coturn.slotPorts must leave room for every slot and overlap neither the relay ports nor the listening ports.";
      }
      {
        # The switch sends a listener's port and transport to the current
        # generation.
        assertion = !(lib.any (listener: lib.any (entry: entry.proto == listener.proto && overlaps entry.port (single listener.port)) relayEntries) listenerEntries);
        message = "coturn's listener and relay ports must be distinct on the same transport.";
      }
      {
        assertion = plainFiles == [];
        message = "idr.coturn.settings must give ${lib.concatStringsSep ", " plainFiles} as secret references: for a file of the machine, declare idr.secrets.<name>.path and use config.idr.secrets.<name>.";
      }
      {
        # The staging manifest lists one space-separated path and name per line.
        assertion = lib.all (secret: builtins.match "[^ \n]*" (toString secret.path) != null) references;
        message = "idr.coturn needs secret paths without spaces or line breaks.";
      }
      {
        assertion = !(settings ? cert) || settings ? pkey;
        message = "idr.coturn.settings.cert needs pkey, which may be the same combined file.";
      }
    ];

    idr.coturn.settings = lib.mkMerge [
      {
        no-multicast-peers = lib.mkDefault true;
        # Below the ports that connections of the host and the workload leave
        # from, which coturn's own range, 49152 to 65535, overlaps; the same
        # as a SIP gateway's media ports.
        min-port = lib.mkDefault 20000;
        max-port = lib.mkDefault 29999;
      }
      (lib.mkIf (cfg.relay == "internet") {
        # Special-purpose ranges: private networks, the host's own, shared
        # address space, documentation, benchmarks and the reserved range.
        # coturn itself refuses link-local and unique-local peers, the mesh's
        # among them.
        denied-peer-ip = lib.mkDefault [
          "0.0.0.0-0.255.255.255"
          "10.0.0.0-10.255.255.255"
          "100.64.0.0-100.127.255.255"
          "127.0.0.0-127.255.255.255"
          "172.16.0.0-172.31.255.255"
          "192.0.0.0-192.0.0.255"
          "192.0.2.0-192.0.2.255"
          "192.88.99.0-192.88.99.255"
          "192.168.0.0-192.168.255.255"
          "198.18.0.0-198.19.255.255"
          "198.51.100.0-198.51.100.255"
          "203.0.113.0-203.0.113.255"
          "240.0.0.0-255.255.255.255"
          "64:ff9b:1::-64:ff9b:1:ffff:ffff:ffff:ffff:ffff"
          "100::-100::ffff:ffff:ffff:ffff"
          "2001:db8::-2001:db8:ffff:ffff:ffff:ffff:ffff:ffff"
        ];
      })
      (lib.mkIf (inMesh && cfg.relay == "mesh") {
        allocation-default-address-family = lib.mkDefault "ipv6";
        # Only the services of relayTo, whose ranges coturn allows although
        # they are unique-local.
        denied-peer-ip = lib.mkDefault deniedAll;
        allowed-peer-ip = map meshRange cfg.relayTo;
      })
      (lib.mkIf privateRelay {
        allowed-peer-ip = lib.mkDefault privateAllowed;
        denied-peer-ip = lib.mkDefault deniedAll;
      })
      (lib.mkIf localRelay {
        # The supervisor allows the address of the relays.
        denied-peer-ip = lib.mkDefault deniedAll;
        allocation-default-address-family = lib.mkDefault "ipv6";
      })
      (lib.mkIf (privateRelay && !lib.any (addr: !(lib.hasInfix ":" addr)) cfg.privateAddresses) {
        allocation-default-address-family = lib.mkDefault "ipv6";
      })
    ];

    idr.coturn.ipsecRules = {
      inbound = privateListenerEntries ++ privateRelayEntries;
      outbound = [];
      outboundLocal = lib.filter (entry: entry.proto == "udp") privateListenerEntries ++ privateRelayEntries;
    };

    idr.mesh = lib.mkIf inMesh {
      # Every peer may use the gateway over the mesh, as a client.
      firewall.input = lib.concatMapStrings (entry: "meta l4proto ${entry.proto} ct original proto-dst ${toString entry.port} accept\n") listenerEntries;
      # Those that relays reach also send to the relay ports.
      peers = lib.genAttrs cfg.relayTo (_: {inbound = top.idr-lib.portRules relayEntries;});
    };
    idr.network = {
      # The mesh runs the switch in its namespace itself.
      units = lib.mkIf (!inMesh) ["switch"];
      keepCapabilities.services.switch = lib.mkIf (!inMesh) ["CAP_NET_ADMIN"];
      nftables.tables = {
        coturn_private = lib.mkIf (cfg.privateAddresses != []) {content = privateFirewall;};
        coturn_local = lib.mkIf (localRelay && relayEntries != []) {content = localFirewall;};
      };
      links.physical.publish =
        # Report missing sources at public.enable before validating individual publications.
        lib.optionalAttrs (cfg.public.enable && hasPublicSources) (lib.mapAttrs (_: entry: entry // {inherit (cfg.public) sources;}) listenerRules)
        // lib.optionalAttrs (cfg.relay == "internet") (lib.listToAttrs (map (entry:
          lib.nameValuePair "coturn-relay-${entry.proto}" (entry // {sources = lib.mkDefault top.idr-lib.allNetworks;}))
        relayEntries));
      # Relays send to any port that peers use, from 1024 up. A mesh-mode gateway
      # with public listeners sends UDP to its clients' ports, when it sends
      # first after a silence that outlasted the flow; its relays are on the
      # mesh.
      dns.upstream = lib.mkIf (cfg.relay == "internet" || cfg.public.enable) (lib.mkDefault "physical");
      links.physical.routes = lib.mkIf (cfg.relay == "internet" || cfg.public.enable) (top.idr-lib.uplinkRoutes (top.idr-lib.portRules (
        map (entry:
          entry
          // {
            port = {
              from = 1024;
              to = 65535;
            };
          })
        (
          if cfg.relay == "internet" || cfg.relay == null
          then lib.unique (map (entry: {inherit (entry) proto;}) relayEntries ++ lib.optional (cfg.public.enable && (listeners.udp != null || listeners.dtls != null)) {proto = "udp";})
          else [{proto = "udp";}]
        )
      )));
    };

    idr.telemetry.metrics.coturn = {
      format = "prometheus";
      file = data.metricsFile;
    };
    idr.telemetry.alerts.idr-coturn.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;

    configData = {
      "coturn.json".text = builtins.toJSON data;
      # Each secret as "<source path> <name>", which root copies for the
      # gateway's user.
      "secrets".text = lib.concatMapStrings (secret: "${toString secret.path} ${secretName secret}\n") references;
    };

    # A deployment reloads the gateway itself when a SOPS secret that it uses
    # changes, and so fails when it cannot apply it.
    idr.secrets-reloads = lib.unique (map (secret: secret.reloadTarget) references);
    idr.secrets-used = references ++ lib.optional (cfg.userdbPassword != null) cfg.userdbPassword;
    # libpq takes a quoted value, in which `\` and `'` are escaped. A line
    # end of the password's file is no part of it, as of the other secrets.
    idr.secrets = lib.mkIf (cfg.userdbPassword != null) {
      coturn-psql-userdb = {
        secrets.PASSWORD = cfg.userdbPassword;
        exec = pkgs.writers.writeNu "coturn-psql-userdb" ''
          let password = $env.PASSWORD | str trim --right --char "\n" | str trim --right --char "\r" | str replace --all '\' '\\' | str replace --all "'" "\\'"
          ${builtins.toJSON (cfg.settings.psql-userdb or "")} + " password='" + $password + "'"
        '';
      };
    };

    process.argv = [supervisor "run" directory];

    # Stage renewed files through the same root helper as a deployment. A
    # running supervisor keeps its original supplementary groups on reload.
    systemd.paths.${renewal} = {
      wantedBy = ["paths.target"];
      pathConfig.PathChanged = watchedFiles;
    };
    systemd.services.${renewal} = {
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe' systemdPackage "systemctl"} reload ${unit}.service";
      };
    };

    systemd.service = let
      copySecrets = "+${supervisor} secrets ${directory}";
    in {
      # Every change reloads: the supervisor starts a new generation, signals
      # renewed certificates or applies the database, and the running
      # generations go on.
      reloadIfChanged = true;
      stopIfChanged = false;
      restartTriggers = [config.configData."coturn.json".text config.configData.secrets.text];
      wants = ["${unit}-switch.service"];
      serviceConfig = {
        RuntimeDirectory = runtimeDirectory;
        RuntimeDirectoryMode = "0700";
        # The generations and their files stay while the supervisor restarts:
        # it finds them again, and they keep their allocations.
        RuntimeDirectoryPreserve = "restart";
        StateDirectory = stateDirectory;
        KillMode = "process";
        # A turnserver that the kernel ends for want of memory is replaced; the
        # others go on.
        OOMPolicy = "continue";
        ExecStartPre = [copySecrets];
        ExecReload = [copySecrets "${supervisor} reload ${directory}"];
        ExecStop = "${supervisor} stop ${directory}";
        # Also what a reload waits for: a new generation and the switch.
        TimeoutStartSec = 120;
        AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
        LimitNOFILE = 1048576;
        Restart = "always";
        RestartSec = 2;
      };
    };

    # Root in the gateway's network namespace, outside the workload: sends new
    # traffic to the generation that the supervisor names.
    idr.preset.units.switch.enable = false;
    idr.preset.units.${renewal}.enable = false;
    systemd.services.switch = {
      description = "coturn generation switch of the gateway ${unit}";
      requires = lib.mkIf inMesh ["idr-mesh-netns@${unit}.service"];
      after = lib.mkIf inMesh ["idr-mesh-netns@${unit}.service"];
      partOf = ["${unit}.service"];
      # A deployment's reload of the gateway needs the running switch: it is
      # replaced after the reload.
      stopIfChanged = false;
      serviceConfig = hardening.network ({
          ExecStart = "${supervisor} switch ${directory} /run/${runtimeDirectory}";
          RuntimeDirectory = "${runtimeDirectory}-switch";
          RuntimeDirectoryMode = "0755";
          # What it applied last, which it starts from again.
          RuntimeDirectoryPreserve = "yes";
          DynamicUser = false;
          # The gateway reads the applied generation from this directory.
          UMask = "0022";
          CapabilityBoundingSet = ["CAP_NET_ADMIN" "CAP_DAC_READ_SEARCH"];
          Restart = "always";
          RestartSec = 2;
        }
        // lib.optionalAttrs inMesh {
          NetworkNamespacePath = "/run/idr-mesh-netns/${unit}/namespace";
        });
    };
  };
}
