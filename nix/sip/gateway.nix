# A SIP gateway: Kamailio and rtpengine in one mesh workload, between the
# applications that import modules.service.sip and the internet.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) hardening;
  cfg = config.idr.sip.gateway;
  private = cfg.privateAddresses != [];
  publicBindings = lib.optional (!private) (builtins.toJSON config.idr.network.localAddresses);
  ipv6 = lib.hasInfix ":";
  inherit (top.idr-lib.types) portRule unicastAddress;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  meshId = config.idr.mesh.id;
  common = import ./options.nix {inherit lib;};

  # The service manager names the unit after the service's full name.
  directory = dirOf config.configData."gateway.json".path;
  unit = baseNameOf directory;
  runtimeDirectory = "idr-sip-${unit}";
  # rtpengine's user and group, which the recording unit joins: the unit's name
  # up to an @, as a dynamic user has by default, unless it is invalid or longer
  # than 31 characters. Then systemd would name the user by a hash of its own.
  mediaUser = let
    prefix = builtins.head (lib.splitString "@" "${unit}-rtpengine");
  in
    if builtins.match "[A-Za-z_][A-Za-z0-9_-]{0,30}" prefix != null
    then prefix
    else "idr-sip-${builtins.substring 0 16 (builtins.hashString "sha256" unit)}";
  stateDirectory = "idr-sip-${unit}";

  apps = cfg.apps;
  appIds = lib.attrNames apps;
  # What applications and the gateway's other instances send to Kamailio over
  # the mesh: to 5060 and, with TLS, 5061, which lead to its current
  # generation, and to the ports of a generation itself.
  signalling =
    lib.concatMap (proto: [
      {
        inherit proto;
        port = 5060;
      }
      {
        inherit proto;
        port = {
          inherit (cfg.kamailioPorts) from;
          to = cfg.kamailioPorts.from + 79;
        };
      }
    ]) ["udp" "tcp"]
    ++ [
      {
        proto = "tcp";
        port = 5061;
      }
    ];
  # Each application's dispatcher set, from its ID, so that it stays when
  # other applications come and go. Above the sets of trunk sources.
  setOf = id: toString (300000000 + lib.fromHexString (builtins.substring 0 7 (builtins.hashString "sha256" id)));

  # rtpengine flags for offers to a leg, and the encryptions it accepts.
  media = methods: let
    first = lib.head methods;
    has = method: lib.elem method methods;
  in
    if first == "none"
    then "transport-protocol=RTP/AVP SDES-off DTLS=off"
    else if first == "sdes" && has "none"
    then "transport-protocol=RTP/AVP OSRTP-offer DTLS=off"
    else if first == "sdes"
    then "transport-protocol=RTP/SAVP" + lib.optionalString (!has "dtls") " DTLS=off"
    else "transport-protocol=UDP/TLS/RTP/SAVP" + lib.optionalString (!has "sdes") " SDES-off";
  accepts = methods: ",${lib.concatStringsSep "," methods},";
  # A codec's encoding name, without parameters such as /8000, which SDP
  # compares without case.
  encoding = codec: lib.toLower (lib.head (lib.splitString "/" codec));
  # Codecs of speech: not DTMF (telephone-event), which always remains,
  # comfort noise or redundancy.
  speech = lib.filter (codec: !(lib.elem (encoding codec) ["telephone-event" "cn" "red"]));
  # The codecs of a list that another one names too.
  shared = list: other: lib.filter (codec: lib.elem (encoding codec) (map encoding other)) list;
  # rtpengine flags that convert the caller's media to the codecs that a leg
  # takes, when the offer has none that both legs take; null for any.
  convertFlags = list:
    if list == null
    then null
    else "codec-strip-all allow-no-codec-media codec-except-telephone-event " + lib.concatMapStringsSep " " (codec: "codec-transcode-${codec}") (speech list);
  # Codecs that rtpengine both decodes and encodes here.
  transcodable = ["PCMU" "PCMA" "G722" "G723" "G726-16" "G726-24" "G726-32" "G726-40" "L16" "X-L16" "opus" "speex"];
  # The codecs that a trunk or client group and its application both take;
  # null for any.
  bothOf = party: app:
    if party == null
    then app
    else if app == null
    then party
    else shared party app;
  # The codecs that a trunk or client group and its application both take,
  # which offers between them keep as they come, without one of them no
  # media; and what the trunk or client group takes, its application's
  # without a list of its own. null for any.
  codecFlags = party: app: let
    both = bothOf party app;
  in {
    both =
      if both == null
      then null
      else lib.concatStringsSep "," (map encoding (speech both));
    pass =
      if both == null
      then null
      else "codec-strip-all allow-no-codec-media " + lib.concatMapStringsSep " " (codec: "codec-except-${codec}") (lib.unique (both ++ ["telephone-event"]));
    convert = convertFlags (
      if party == null
      then app
      else party
    );
  };
  # For a trunk or client group with in-band DTMF, the codecs of offers in
  # which the gateway converts it: those that it and its application both take
  # and rtpengine converts. null for RFC 4733 events.
  inbandCodecs = party: app: let
    both = bothOf party.codecs app.codecs;
  in
    if party.dtmf != "inband"
    then null
    else
      lib.concatStringsSep "," (map encoding (
        if both == null
        then transcodable
        else shared (speech both) transcodable
      ));

  # Trunks of all applications, by key.
  trunks = lib.concatMapAttrs (id: app:
    lib.mapAttrs' (name: trunk:
      lib.nameValuePair "t-${id}-${name}" (trunk
        // {
          app = id;
          inherit name;
        }))
    app.trunks)
  apps;
  clients = lib.concatMapAttrs (id: app:
    lib.mapAttrs' (name: client:
      lib.nameValuePair "c-${id}-${name}" (client
        // {
          app = id;
          inherit name;
        }))
    app.clients)
  apps;

  # Trunks are recognized by their source: the trunk's sources, or the
  # addresses its host resolves to. Trunks with the same sources form one
  # set, and the numbers of its inbound trunks choose the trunk of a call. A
  # set's number, from 1000, follows from its sources, so that it stays the
  # same while other sets come and go.
  # A registered contact selects its provider account before the gateway
  # checks the source address. Accounts can share a registrar.
  sourceKey = trunk:
    if trunk.sources != "auto"
    then "s:" + lib.concatStringsSep "," (lib.sort lib.lessThan trunk.sources)
    else if trunk.registration != null
    then "r:" + accountOf trunk
    else "h:" + trunk.host;
  accountOf = trunk: "${lib.toLower trunk.host}|${toString trunk.port}|${trunk.transport}|${trunk.registration.user}|${lib.toLower trunk.registration.domain}";
  isInbound = trunk: trunk.direction != "outbound";
  isOutbound = trunk: trunk.direction != "inbound";
  setKeys = lib.unique (lib.mapAttrsToList (_: sourceKey) trunks);
  setId = key: toString (1000 + lib.fromHexString (builtins.substring 0 7 (builtins.hashString "sha256" key)));
  # Kamailio's permissions table interprets a zero mask as a single host.
  permissionRanges = network:
    if !lib.hasSuffix "/0" network
    then [network]
    else if ipv6 network
    then ["::/1" "8000::/1"]
    else ["0.0.0.0/1" "128.0.0.0/1"];
  sets = lib.listToAttrs (map (key: let
    members = lib.filterAttrs (_: trunk: sourceKey trunk == key) trunks;
    inboundMembers = lib.filterAttrs (_: isInbound) members;
    first = lib.head (lib.attrValues members);
  in
    lib.nameValuePair (setId key) {
      sources =
        if lib.hasPrefix "s:" key
        then lib.concatMap permissionRanges first.sources
        else [];
      host =
        if lib.hasPrefix "h:" key
        then first.host
        else null;
      # Older supervisors read this flag before handing over on reload.
      open = false;
      # Keep these addresses out of the general permissions table. They
      # identify the provider only within the registered account.
      provider =
        if lib.hasPrefix "r:" key
        then first.host
        else null;
      # SRV records to look the host up by, for trunks without a port.
      srv = lib.unique (map srvName (lib.filter (trunk: trunk.port == null) (lib.attrValues members)));
      calledNumber = (lib.head (lib.attrValues inboundMembers ++ [first])).calledNumber;
      trunks = lib.attrNames members;
      inbound = lib.attrNames inboundMembers;
      numbers = lib.concatMapAttrs (key: trunk:
        if trunk.numbers == []
        then {"*" = key;}
        else lib.genAttrs trunk.numbers (_: key))
      inboundMembers;
    })
  setKeys);
  # The SRV records of a trunk's host, for its transport.
  srvName = trunk:
    {
      udp = "_sip._udp.";
      tcp = "_sip._tcp.";
      tls = "_sips._tcp.";
    }.${
      trunk.transport
    }
    + trunk.host;
  setOfTrunk = key: lib.findFirst (set: lib.elem key sets.${set}.trunks) null (lib.attrNames sets);

  # TLS profiles: Kamailio's parameters, whose files are secrets that the
  # gateway stages.
  tlsTrunks = lib.filterAttrs (_: trunk: trunk.transport == "tls") trunks;
  tlsSecret = side: name: field: "sip-profile-" + builtins.hashString "sha256" (builtins.toJSON [side name field]);
  tlsSettings = side: name: profile:
    lib.mapAttrs (field: value:
      if builtins.isAttrs value
      then "/run/${runtimeDirectory}/secrets/${tlsSecret side name field}"
      else if builtins.isBool value
      then
        (
          if value
          then "yes"
          else "no"
        )
      else toString value)
    profile;
  tlsSecrets = side: profiles:
    lib.concatMapAttrs (name: profile:
      lib.mapAttrs' (field: source: lib.nameValuePair (tlsSecret side name field) source)
      (lib.filterAttrs (_: builtins.isAttrs) profile))
    profiles;
  tlsProfileType = types.submodule {
    freeformType = types.attrsOf (types.oneOf [types.singleLineStr types.int types.bool]);
    options = lib.genAttrs ["certificate" "private_key" "ca_list" "crl"] (field:
      mkOption {
        type = types.nullOr top.idr-lib.types.secret;
        default = null;
        description = "Secret for Kamailio's `${field}` TLS profile parameter, such as `{ path = \"/etc/carrier/root.pem\"; }` for a file of the machine.";
      });
  };
  # Kamailio's aliases of parameters, which would escape the gateway's defaults
  # and its staging of files, and a key's passphrase, which would be in the
  # store.
  refusedTlsParameters = ["tls_method" "verify_cert" "require_cert" "cert_file" "pkey_file" "calist_file" "private_key_password" "pkey_password"];
  setParameters = lib.mapAttrs (_: lib.filterAttrs (_: value: value != null));
  clientProfiles = setParameters cfg.tls.clientProfiles;
  serverProfiles = lib.mapAttrs' (name: lib.nameValuePair (lib.toLower name)) (setParameters cfg.tls.serverProfiles);

  # Provider accounts that the gateway registers, by the name of the mesh lease
  # whose holder registers them.
  registering = lib.filterAttrs (_: trunk: trunk.registration != null) trunks;
  leaseOf = account: "sip-" + builtins.substring 0 16 (builtins.hashString "sha256" account);
  registrations = lib.listToAttrs (map (account: let
    members = lib.filterAttrs (_: trunk: accountOf trunk == account) registering;
    key = lib.head (lib.attrNames members);
    first = members.${key};
    set = setOfTrunk key;
  in
    lib.nameValuePair (leaseOf account) {
      inherit (first) host port transport;
      inherit (first.registration) user authUser realm expires;
      domain =
        if lib.hasInfix ":" first.registration.domain
        then "[${first.registration.domain}]"
        else first.registration.domain;
      srv = srvName first;
      password = secretPath "sip-${first.app}-r-${first.name}";
      # The set of calls to the registered address.
      inherit set;
    }) (lib.unique (lib.mapAttrsToList (_: accountOf) registering)));

  secretPath = name: toString config.idr.secrets.${name}.path;
  # A setting as Kamailio's tables take it: "1", or nothing.
  flag = value:
    if value
    then "1"
    else null;
  # A limit of calls as Kamailio's tables take it, or nothing.
  limit = lib.mapNullable toString;

  # What the supervisor turns into Kamailio's tables.
  data = {
    inherit (cfg) privateAddresses;
    apps =
      lib.mapAttrs (id: app: {
        set = setOf id;
        prefix = "${app.ipv6Prefix}:${lib.concatMapStringsSep ":" (i: builtins.substring (i * 4) 4 id) [0 1 2]}::";
        inherit (app) port transport addresses health;
        media = media app.mediaEncryption;
        accepts = accepts app.mediaEncryption;
        convert = convertFlags app.codecs;
        t38 = flag app.t38;
        pings = flag app.pings;
        maxCalls = limit app.maxCalls;
        record = flag app.recording;
        authUser = app.authUser;
        password =
          if app.authUser == null
          then null
          else secretPath "sip-${id}";
      })
      apps;
    trunks =
      lib.mapAttrs (key: trunk: {
        inherit (trunk) app name host transport domain fromUser callerId authUser realm outboundNumbers;
        uriHost = top.idr-lib.normalizeHost trunk.host;
        requestUriDomain = top.idr-lib.normalizeHost trunk.requestUriDomain;
        identityDomain = top.idr-lib.normalizeHost trunk.identityDomain;
        # For requests in the trunk's calls, which an outbound trunk has no
        # set for.
        sources = lib.optionalString (trunk.sources != "auto") (lib.concatStringsSep ";" trunk.sources);
        port =
          if trunk.port == null
          then ""
          else toString trunk.port;
        "in" =
          if isInbound trunk
          then "1"
          else "0";
        out =
          if isOutbound trunk
          then "1"
          else "0";
        set = setOfTrunk key;
        media = media trunk.mediaEncryption;
        accepts = accepts trunk.mediaEncryption;
        codecs = codecFlags trunk.codecs apps.${trunk.app}.codecs;
        t38 = flag trunk.t38;
        dtmf = inbandCodecs trunk apps.${trunk.app};
        pings = flag trunk.pings;
        maxCalls = limit trunk.maxCalls;
        # Checks of its servers, which only calls to SRV targets can skip.
        checks = flag (trunk.checks && trunk.port == null && isOutbound trunk);
        record = flag trunk.recording;
        password =
          if trunk.authUser == null
          then null
          else secretPath "sip-${trunk.app}-t-${trunk.name}";
      })
      trunks;
    inherit sets registrations;
    listeners = {
      udp = cfg.udp.port;
      tcp = cfg.tcp.port;
      tls = tlsPort;
      wss = wssPort;
    };
    # Pages whose browsers may connect over WebSocket: any, or these.
    origins =
      if lib.any (client: client.origins == []) wssClients
      then []
      else lib.unique (lib.concatMap (client: client.origins) wssClients);
    # Certificates of the public TLS listener, and whether applications use
    # TLS over the mesh, the client profiles of the hosts of trunks over TLS,
    # and the server profiles.
    tls = {
      certificates =
        lib.mapAttrsToList (name: certificate: {
          path = secretPath "sip-tls-${name}";
          inherit (certificate) domains;
        })
        certificates;
      mesh = lib.any (app: app.transport == "tls") (lib.attrValues apps);
      clients = lib.mapAttrs' (_: trunk:
        lib.nameValuePair ("trunk:" + trunk.host) (
          {server_name = trunk.host;}
          // lib.optionalAttrs (trunk.tlsProfile != null)
          (tlsSettings "client" trunk.tlsProfile (clientProfiles.${trunk.tlsProfile} or {}))
        ))
      tlsTrunks;
      servers = lib.mapAttrs (tlsSettings "server") serverProfiles;
    };
    media = cfg.mediaPorts;
    inherit (cfg) kamailioPorts;
    meshPrefix = config.idr.mesh.ipv6Prefix;
    # The gateway's own service, whose instances share registrations.
    id = config.idr.mesh.id;
    replicas = cfg.replicas.psk != null;
    recovery = cfg.recovery != null;
    inherit (cfg) drainLimit emergencyNumbers;
    # Each Kamailio's CDR files and SIP captures, when the gateway has them.
    cdrs =
      if cfg.cdrs.enable
      then {inherit (cfg.cdrs) rotation directory;}
      else null;
    captures =
      if cfg.captures.enable
      then {inherit (cfg.captures) directory;}
      else null;
    # The records that the gateway keeps room for, also those of a kind that is
    # off now.
    records = {
      inherit (cfg) keepFree;
      kinds =
        lib.mapAttrsToList (name: kind: {
          inherit name;
          inherit (kind) directory minAge;
          upload = kind.upload != null;
        })
        kinds;
    };
    clients =
      lib.mapAttrs (_: client: {
        inherit (client) app domain users;
        t38 = flag client.t38;
        dtmf = inbandCodecs client apps.${client.app};
        pings = flag client.pings;
        # Browsers only where listed: they need their own origins and media.
        transports = ",${lib.concatStringsSep "," (
          if client.transports == null
          then ["udp" "tcp" "tls"]
          else client.transports
        )},";
        sources = lib.concatStringsSep ";" client.sources;
        media = media client.mediaEncryption;
        accepts = accepts client.mediaEncryption;
        codecs = codecFlags client.codecs apps.${client.app}.codecs;
        maxCalls = limit client.maxCalls;
        inherit (client) registration;
        authentication =
          if client.authentication == null
          then null
          else {
            inherit (client.authentication) realm;
            # Each user's password or hash: as text, or the path of its
            # secret.
            users =
              lib.mapAttrs (user: credentials: {
                inherit (credentials) hashed numbers;
                text = credentials.ha1;
                secret =
                  if credentials.ha1 != null
                  then null
                  else secretPath (common.clientSecret client.app client.name user);
              })
              client.authentication.users;
            inherit (client.authentication) oidc;
          };
      })
      clients;
  };

  # The parties that reach the gateway over a transport, in either direction:
  # a provider also sends requests in calls that the application made.
  # Client groups without a list take every transport but WebSocket.
  partiesOver = transport:
    lib.filter (trunk: trunk.transport == transport) (lib.attrValues trunks)
    ++ lib.filter (client:
      if client.transports == null
      then transport != "wss" && offers transport
      else lib.elem transport client.transports) (lib.attrValues clients);
  # Kamailio checks automatic sources at runtime, after DNS or registration.
  signallingPorts = lib.concatMapAttrs (transport: port: let
    parties = partiesOver transport;
  in
    lib.optionalAttrs (port != null && parties != []) {
      "sip-${transport}" = {
        inherit port;
        proto =
          if transport == "udp"
          then "udp"
          else "tcp";
        sources =
          if lib.any (party: party.sources == "auto") parties
          then top.idr-lib.allNetworks
          else lib.unique (lib.concatMap (party: party.sources) parties);
      };
    })
  data.listeners;
  publicPorts = lib.attrValues signallingPorts;
  mediaRule = {
    proto = "udp";
    port = cfg.mediaPorts;
  };
  trunkDestination = trunk: {
    proto =
      if trunk.transport == "udp"
      then "udp"
      else "tcp";
    port =
      if trunk.port == null
      then {
        from = 1;
        to = 65535;
      }
      else trunk.port;
  };
  clientDestinations =
    # Clients over TCP, when the gateway opens a connection to them.
    lib.optional (lib.any (client:
      lib.any offers (
        if client.transports == null
        then ["tcp" "tls" "wss"]
        else lib.remove "udp" client.transports
      )) (lib.attrValues clients)) {
      proto = "tcp";
      port = {
        from = 1024;
        to = 65535;
      };
    }
    # OpenID providers, for their keys.
    ++ map (issuer: let
      # The authority's port, after a bracketed IPv6 address too.
      authority = builtins.match "https://(\\[[^]]+]|[^]/:[]+)(:([0-9]+))?([/?#].*)?" issuer;
      port =
        if authority == null
        then null
        else lib.elemAt authority 2;
    in {
      proto = "tcp";
      port =
        if port != null
        then lib.toInt port
        else 443;
    }) (lib.unique (lib.concatMap (client: lib.optional (client.authentication != null && client.authentication.oidc != null) client.authentication.oidc.issuer) (lib.attrValues clients)));
  # The public link filters before DNAT. On a private attachment enforce
  # the same listener/source pairs, and keep the internal slot ports closed.
  privateInput = local: let
    family =
      if ipv6 local
      then "ip6"
      else "ip";
    allowed = entry: let
      sources = lib.filter (source: ipv6 source == ipv6 local) entry.sources;
    in
      lib.optionalString (sources != []) "${family} saddr { ${lib.concatStringsSep ", " sources} } meta l4proto ${entry.proto} ct original proto-dst ${toString entry.port} accept\n";
  in ''
    chain private_${family} {
      ct state established,related accept
      ${lib.concatMapStrings allowed publicPorts}meta l4proto udp ct original proto-dst ${toString cfg.mediaPorts.from}-${toString cfg.mediaPorts.to} accept
      meta l4proto { udp, tcp } drop
    }
  '';
  serverIdentity = cfg.tls.certificates != {} || lib.any (profile: profile ? certificate && profile ? private_key) (lib.attrValues serverProfiles);
  tlsPort =
    if serverIdentity
    then cfg.tls.port
    else null;
  wssPort =
    if serverIdentity
    then cfg.wss.port
    else null;
  # Whether the gateway offers a transport publicly.
  offers = transport:
    {
      udp = cfg.udp.port != null;
      tcp = cfg.tcp.port != null;
      tls = tlsPort != null;
      wss = wssPort != null;
    }
    .${
      transport
    };
  wssClients = lib.filter (client: client.transports != null && lib.elem "wss" client.transports) (lib.attrValues clients);

  gatewayCfg = ''
    #!define MODULE_PATH "${cfg.packages.kamailio}/lib/kamailio/modules/"
    #!define RUNTIME "/run/${runtimeDirectory}"
    #!define DB_URL "text:///run/${runtimeDirectory}/db"
    #!define DISPATCHER_LIST "/run/${runtimeDirectory}/db/dispatcher.list"
    #!define PIKE_DENSITY ${toString (cfg.protection.requestsPerSecond * 2)}
    #!define AUTH_FAILURES ${toString cfg.protection.authFailures}
    #!define TRANSCODABLE "${lib.concatStringsSep "," transcodable}"
    #!define TRANSCODING ${
      if cfg.transcoding
      then "1"
      else "0"
    }
    #!define BAN_TABLE "ban=>size=12;autoexpire=${toString cfg.protection.banTime};updateexpire=0;"
    #!define DIALOG_SCHEMA "${dialogSchema}"
    #!define DIALOG_LIFETIME ${toString cfg.dialogTimeout}
    #!define CHECKS_TIMER "name=checks;interval=${toString cfg.trunkChecks.interval};mode=1;"
    #!define CHECK_FAILURES ${toString cfg.trunkChecks.failures}
    #!define CHECKS_TABLE "checks=>size=8;autoexpire=${toString checksExpire};initval=0;"
    #!define DOWN_TABLE "down=>size=8;autoexpire=${toString checksExpire};"
    #!define SERVERS_TABLE "servers=>size=8;autoexpire=${toString checksExpire};"
    #!define CHECK_LIFETIME ${toString (2 * cfg.trunkChecks.interval + 10)}
    ${lib.optionalString cfg.cdrs.enable ''
      #!define CDRS
      #!define CDRS_DIR "${cfg.cdrs.directory}"
      #!define CDR_CLAIM "SET %s %s NX EX ${toString (lib.max 172800 (cfg.dialogTimeout + 86400))}"
    ''}
    ${lib.optionalString cfg.captures.enable ''
      #!define CAPTURES
      #!define CAPTURES_DIR "${cfg.captures.directory}"
      #!define CAPTURES_ROTATION ${toString cfg.captures.rotation}
    ''}
    #!define RECORDING_NAME_LONG (${recordingNameLong})
  '';
  # What the checks found of a server is forgotten some checks after the
  # last one, as when a trunk names it no more: more than a new generation
  # takes to count its failures, as each check takes up to tm's 8 seconds.
  checksExpire = (cfg.trunkChecks.failures + 2) * (cfg.trunkChecks.interval + 10);

  recordsRoot = "/var/lib/idr-sip/${unit}";
  recordingWork = "/run/idr-sip/recordings";
  uploadDirectory = "/run/idr-sip/upload";
  captureMedia = cfg.captures.enable && cfg.captures.media;

  # Whether a part of a recording's name between slashes is never . or ..:
  # its placeholders that may yield dots, as the Call-ID and numbers do, share
  # it with something else, which yields no dot.
  safeNamePart = part: let
    pieces = builtins.split "(%[{](caller|called)[}]|%[{][^}]*[}]|%[cl0-9][0-9]*)" part;
    known = ["%{application}" "%{party}" "%{direction}"];
    dotted = lib.filter (match: !(lib.elem (lib.head match) known)) (lib.filter lib.isList pieces);
    rest = lib.concatMapStrings (piece:
      if lib.isString piece
      then piece
      else if lib.elem (lib.head piece) known
      then "x"
      else "")
    pieces;
  in
    dotted == [] || builtins.match "[.]*" rest == null;
  # Whether a call's recording would have a name longer than 255 bytes, as
  # a Kamailio expression of the escaped lengths of its Call-ID and numbers:
  # the name of rtpengine's spool file, with 22 bytes more than the Call-ID,
  # and each part of the recording's name, which the end of a name in
  # .partial, an extension and a number for a name that is taken lengthen.
  recordingNameLong = let
    lengthOf = token:
      {
        "%%" = 1;
        "%Y" = 4;
        "%m" = 2;
        "%d" = 2;
        "%H" = 2;
        "%M" = 2;
        "%S" = 2;
        "%u" = 6;
        "%t" = 3;
        "%r" = 16;
        "%{application}" = 12;
        "%{party}" = 40;
        "%{direction}" = 8;
      }
      .${
        token
      }
      or (
        # A prefix of the Call-ID.
        if builtins.match "%[0-9]+" token != null
        then lib.toInt (lib.removePrefix "%" token)
        else 0
      );
    parts = lib.splitString "/" cfg.recordings.fileName;
    part = index: text: let
      pieces = builtins.split "(%[{][^}]*[}]|%[0-9]+|%.)" text;
      tokens = map lib.head (lib.filter lib.isList pieces);
      count = token: toString (lib.count (other: other == token) tokens);
      fixed =
        lib.stringLength (lib.concatStrings (lib.filter lib.isString pieces))
        + lib.foldl' (sum: token: sum + lengthOf token) 0 tokens
        + (
          if index == lib.length parts - 1
          then 16
          else 0
        );
    in "${toString fixed} + ${count "%c"} * $var(nameCallId) + ${count "%{caller}"} * $var(nameCaller) + ${count "%{called}"} * $var(nameCalled) > 255";
  in
    lib.concatStringsSep " || " (["$var(nameCallId) + 22 > 255"] ++ lib.imap0 part parts);
  # Where rtpengine leaves recorded calls' metadata for the recording daemon.
  recordingSpool = "/run/${runtimeDirectory}-rtpengine/recordings";
  # The gateway's programs, each with the tools that it calls. A program that
  # gives way to a new version of itself finds that by its own path.
  # Each is a package of its own, so that a change of one leaves the units of
  # the others alone, as rtpengine and Valkey, which have the calls.
  program = name: package: tools: arguments:
    pkgs.runCommand name {
      nativeBuildInputs = [pkgs.makeWrapper];
      meta.mainProgram = name;
    } ''
      makeWrapper ${lib.getExe package} $out/bin/${name} ${lib.escapeShellArgs (
        ["--set" "IDR_SIP_PROGRAM" "${placeholder "out"}/bin/${name}"]
        ++ lib.optionals (tools != []) ["--prefix" "PATH" ":" (lib.makeBinPath tools)]
        ++ lib.concatMap (argument: ["--add-flag" argument]) arguments
      )}
    '';
  recordsPackage = pkgs.callPackage ./records {};
  records = program "idr-sip-records" recordsPackage [pkgs.rclone pkgs.tcpdump pkgs.ffmpeg-headless] [];
  # The recording daemon's command for each finished recording.
  recorded = program "idr-sip-recorded" recordsPackage [] ["finished" recordingWork];
  recordingConfig = pkgs.writeText "rtpengine-recording.conf" (lib.generators.toINI {} {
    rtpengine-recording =
      {
        table = -1;
        spool-dir = recordingSpool;
        # Finished recordings move out of here, without the end of their
        # names here, which keeps them apart.
        output-dir = "${recordingWork}/.partial";
        output-chmod-dir = "0770";
        output-pattern = "${cfg.recordings.fileName}~%S%u";
        output-format = cfg.recordings.format;
        output-mixed = true;
        # The public party's audio in the first channel, the application's in
        # the second, as Kamailio's offers place them.
        mix-method = "channels";
        mix-num-inputs = 2;
        notify-command = lib.getExe recorded;
        num-threads = 2;
        foreground = true;
        log-stderr = true;
      }
      // lib.optionalAttrs (cfg.recordings.format == "mp3") {
        resample-to = 16000;
        mp3-bitrate = 32000;
      };
  });
  # The kinds of records, and how the uploader takes their files: complete
  # once unchanged for minAge seconds, CDR files and captures after their
  # rotation; finished recordings at once. Files whose names end in drop go
  # without upload once complete, as do empty ones.
  kinds = {
    cdrs = {
      inherit (cfg.cdrs) directory;
      upload = destination cfg.cdrs;
      # Kamailio's CDR files rotate within five seconds of their time,
      # captures at their first message after it.
      minAge = cfg.cdrs.rotation + 15;
      drop = [];
    };
    captures = {
      inherit (cfg.captures) directory;
      upload = destination cfg.captures;
      minAge = cfg.captures.rotation + 15;
      # sipdump's notes of Kamailio's processes, beside its captures.
      drop = [".meta"];
    };
    recordings = {
      inherit (cfg.recordings) directory;
      upload = destination cfg.recordings;
      minAge = 0;
      drop = [];
    };
  };
  # The short form for S3, as an rclone remote.
  destination = kind:
    if kind.s3 == null
    then kind.upload
    else let
      inherit (kind) s3;
    in {
      path = s3.bucket + "/" + s3.prefix;
      remote = {
        type = "s3";
        provider = "Other";
        # The bucket exists; the keys need not create buckets.
        no_check_bucket = true;
        inherit (s3) endpoint region;
        access_key_id = s3.accessKeyId;
        secret_access_key = s3.secretAccessKey;
      };
    };
  # Also once a kind is off, for its files that are left.
  uploads = lib.filterAttrs (_: kind: kind.upload != null) kinds;
  remoteVariable = key: "RCLONE_CONFIG_RECORDS_${lib.toUpper key}";
  remoteSecrets = upload: lib.filterAttrs (_: top.idr-lib.isSecret) upload.remote;
  # Each uploader has its own user and access to just one kind of records.
  # The recorder needs one mount for atomic renames from .partial to ready.
  # Only ready is shared with the uploader.
  recordMounts =
    lib.mapAttrs' (kind: entry:
      lib.nameValuePair "sip-${unit}-${kind}" {
        source = entry.directory;
        create.enable = true;
        units =
          lib.optionalAttrs (kind == "captures" && captureMedia) {capture = {};}
          // lib.optionalAttrs (kind == "recordings") {recording = {};}
          // lib.optionalAttrs (uploads ? ${kind}) {"upload-${kind}".target = uploadDirectory;};
      })
    kinds
    // {
      "sip-${unit}-recording-work" = {
        source = dirOf cfg.recordings.directory;
        target = recordingWork;
        create.enable = true;
        units.recording = {};
      };
    };
  recordUnits = {options, ...}: {
    config = lib.mkMerge [
      {
        assertions = [
          {
            assertion = options ? idr.sharedMounts;
            message = "idr.sip.gateway needs IDR's systemd NixOS module to share call records.";
          }
        ];
        idr.secrets-used = lib.concatMap (entry: lib.attrValues (remoteSecrets entry.upload)) (lib.attrValues uploads);
        systemd.services =
          {
            # rtpengine's recorded calls as audio files, from its spool, which
            # goes with it, and their media, which it sends over the
            # workload's Unix sockets. It runs with rtpengine even when no new
            # call needs recording, as recorded calls can still be in progress.
            recording = {
              description = "Call recording of the SIP gateway ${unit}";
              bindsTo = ["${unit}-rtpengine.service"];
              after = ["${unit}-rtpengine.service"];
              wantedBy = ["${unit}-rtpengine.service"];
              serviceConfig = {
                DynamicUser = true;
                SystemCallFilter = config.idr.preset.systemCallFilter ++ ["@chown"];
                # It reads rtpengine's spool as one of its group.
                SupplementaryGroups = [mediaUser];
                # What a recording daemon that stopped left unfinished.
                ExecStopPost = "${lib.getExe records} recover ${recordingWork}";
                ExecStart = "${lib.getExe records} record ${recordingWork} ${lib.getExe' cfg.packages.rtpengine "rtpengine-recording"} ${recordingConfig}";
                RestrictAddressFamilies = ["AF_UNIX"];
                # Each stream of a recorded call is a socket.
                LimitNOFILE = 65536;
                # The times in file names.
                Environment = "TZ=UTC";
                Restart = "always";
                RestartSec = 2;
              };
            };
          }
          // lib.optionalAttrs captureMedia {
            # The calls' media on the workload's interfaces, outside the
            # workload as the switch is, which may capture.
            capture = {
              description = "Media capture of the SIP gateway ${unit}";
              requires = ["idr-mesh-netns@${unit}.service"];
              after = ["idr-mesh-netns@${unit}.service"];
              partOf = ["${unit}.service"];
              serviceConfig = {
                ExecStart = "${lib.getExe records} capture ${cfg.captures.directory} ${toString cfg.captures.rotation} ${toString cfg.mediaPorts.from} ${toString cfg.mediaPorts.to}";
                NetworkNamespacePath = "/run/idr-mesh-netns/${unit}/namespace";
                DynamicUser = true;
                AmbientCapabilities = ["CAP_NET_RAW"];
                RestrictAddressFamilies = ["AF_UNIX" "AF_NETLINK" "AF_PACKET" "AF_INET" "AF_INET6"];
                Restart = "always";
                RestartSec = 2;
              };
            };
          }
          // lib.mapAttrs' (kind: entry: let
            inherit (entry) upload;
            secrets = lib.mapAttrs' (key: lib.nameValuePair (remoteVariable key)) (remoteSecrets upload);
            targets = lib.unique (map (secret: secret.restartTarget) (lib.attrValues secrets));
            settings = pkgs.writeText "idr-sip-upload-${kind}.json" (builtins.toJSON {
              directory = uploadDirectory;
              inherit (entry) minAge drop;
              inherit unit;
              inherit (upload) path;
              credentials = lib.attrNames secrets;
            });
          in
            lib.nameValuePair "upload-${kind}" {
              description = "Upload of the ${kind} of the SIP gateway ${unit}";
              wants = targets;
              after = targets;
              environment =
                {RCLONE_CONFIG = "/dev/null";}
                // lib.mapAttrs' (key: value:
                  lib.nameValuePair (remoteVariable key) (
                    if lib.isBool value
                    then lib.boolToString value
                    # systemd expands percent specifiers in Environment=.
                    else lib.replaceStrings ["%"] ["%%"] (toString value)
                  ))
                (removeAttrs upload.remote (lib.attrNames (remoteSecrets upload)));
              serviceConfig = {
                Type = "oneshot";
                DynamicUser = true;
                LoadCredential = lib.mapAttrsToList (variable: secret: "${variable}:${secret.path}") secrets;
                ExecStart = "${lib.getExe records} upload ${settings}";
              };
            })
          uploads;
      }
      (lib.optionalAttrs (options ? idr.sharedMounts) {idr.sharedMounts = recordMounts;})
      (lib.optionalAttrs (options ? systemd.timers) {
        systemd.timers = lib.mapAttrs' (kind: _:
          lib.nameValuePair "upload-${kind}" {
            wantedBy = ["timers.target"];
            # Also after a run that failed.
            timerConfig = {
              OnCalendar = "*:*:0/30";
              AccuracySec = "1s";
            };
          })
        uploads;
      })
    ];
  };

  recordsDirectory = kind: let
    path = kind + lib.optionalString (kind == "recordings") "/ready";
  in
    mkOption {
      type = types.str;
      default = "${recordsRoot}/${path}";
      defaultText = "/var/lib/idr-sip/<unit>/${path}";
      readOnly = true;
      description = "Directory of the ${kind}.";
    };
  rotationOption = what:
    mkOption {
      type = types.ints.positive;
      default = 3600;
      description = "Seconds after which a new file of ${what} starts.";
    };
  uploadOption = what:
    mkOption {
      type = types.nullOr (types.submodule {
        options = {
          remote = mkOption {
            # rclone names a remote's options with lower-case, underscore-separated keys.
            type =
              types.addCheck (types.attrsOf (types.oneOf [types.str types.bool types.int types.float top.idr-lib.types.secret]))
              (fields: lib.all (key: builtins.match "[a-z][a-z0-9_]*" key != null) (lib.attrNames fields));
            example = lib.literalExpression ''
              {
                type = "s3";
                provider = "AWS";
                region = "eu-central-1";
                access_key_id = "AKIAIOSFODNN7EXAMPLE";
                secret_access_key = config.idr.secrets.records-key;
              }
            '';
            description = "rclone's options of the remote by their names in its configuration file, with the backend's `type`; omitted options take rclone's defaults. An option that is a secret, such as `secret_access_key`, takes a runtime secret reference or a secret source, which the uploader gets as a systemd credential. A password option such as `pass` holds the form that `rclone obscure` prints, as in rclone's configuration file, also in a secret.";
          };
          path = mkOption {
            type = types.str;
            default = "";
            example = "voice-records";
            description = "Destination path within the remote, including the bucket on bucket-based backends. The files go to `<path>/<host name>/<gateway unit>/<file>`, with the machine's host name.";
          };
        };
      });
      default = null;
      description = "Remote for completed ${what}. The gateway retries every 30 seconds and removes successfully uploaded files.";
    };
  s3Option = what:
    mkOption {
      type = types.nullOr (types.submodule {
        options = {
          endpoint = mkOption {
            type = types.strMatching "https?://[^/ ]+";
            example = "https://s3.eu-central-1.amazonaws.com";
            description = "URL of the S3 service.";
          };
          region = mkOption {
            type = types.nonEmptyStr;
            default = "us-east-1";
            description = "Region of the bucket, which signs the requests.";
          };
          bucket = mkOption {
            type = types.strMatching "[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]";
            description = "Bucket that the files go to; it must exist.";
          };
          prefix = mkOption {
            type = types.strMatching "([A-Za-z0-9!_.*'()-]+/)*";
            default = "";
            example = "voice/";
            description = "Key prefix of the files, which go to `<prefix><host name>/<gateway unit>/<file>`, with the machine's host name.";
          };
          accessKeyId = mkOption {
            type = types.nonEmptyStr;
            description = "S3 access key ID for uploads.";
          };
          secretAccessKey = mkOption {
            type = top.idr-lib.types.secret;
            description = "Secret access key, as a runtime secret reference or a secret source.";
          };
        };
      });
      default = null;
      description = ''
        An S3 bucket that ${what} go to once complete: the short form of
        `upload` for S3. The gateway removes the files that it uploaded, keeps
        the others and tries again every 30 seconds. Without a bucket or an
        `upload`, the files stay in `directory`.
      '';
    };
  # Kamailio's dialogs in the gateway's Valkey, as db_redis reads them: a file
  # for each table, with its columns and its version.
  dialogSchema = pkgs.runCommand "idr-sip-dialog-schema" {} ''
    mkdir $out
    printf '%s\n' id/int,hash_entry/int,hash_id/int,callid/string,from_uri/string,from_tag/string,to_uri/string,to_tag/string,caller_cseq/string,callee_cseq/string,caller_route_set/string,callee_route_set/string,caller_contact/string,callee_contact/string,caller_sock/string,callee_sock/string,state/int,start_time/int,timeout/int,sflags/int,iflags/int,toroute_name/string,req_uri/string,xdata/string, 7 > $out/dialog
    printf '%s\n' id/int,hash_entry/int,hash_id/int,dialog_key/string,dialog_value/string, 1 > $out/dialog_vars
    printf '%s\n' id/int,table_name/string,table_version/int, 1 > $out/version
  '';

  supervisor = lib.getExe (program "idr-sip-supervisor" (pkgs.callPackage ./supervisor {}) [pkgs.coreutils pkgs.util-linux pkgs.iproute2 pkgs.curl pkgs.getent pkgs.openssl pkgs.nftables pkgs.conntrack-tools cfg.packages.kamailio] []);
  # rtpengine's own, which changes only with its addresses, ports and settings.
  rtpengineLauncher = lib.getExe (program "idr-sip-rtpengine" (pkgs.callPackage ./launcher {}) [pkgs.iproute2] []);
  rtpengineSettings =
    lib.recursiveUpdate {
      rtpengine = {
        timeout = 60;
        tos = 184;
        delete-delay = 0;
        redis-cmd-timeout = 1000;
      };
    }
    cfg.rtpengine.settings;
  rtpengineConfig = lib.generators.toINI {} rtpengineSettings;
  # The options that launcher/src/IDR/Sip/Rtpengine.hs sets or that its call
  # handover depends on, and listeners on fixed ports, which two rtpengines
  # cannot bind at once during a handover.
  managedRtpengine = [
    "config-file"
    "config-section"
    "interface"
    "interfaces-config"
    "listen-ng"
    "listen-cli"
    "port-min"
    "port-max"
    "table"
    "no-fallback"
    "b2b-url"
    "xmlrpc-format"
    "recording-dir"
    "recording-method"
    "redis"
    "redis-write"
    "redis-subscribe"
    "subscribe-keyspace"
    "active-switchover"
    "pidfile"
    "foreground"
    "listen-udp"
    "listen-tcp"
    "listen-tcp-ng"
    "listen-http"
    "listen-https"
  ];
  reservedRtpengineSettings = lib.intersectLists managedRtpengine (lib.attrNames (cfg.rtpengine.settings.rtpengine or {}));

  # TLS profiles' secrets are used, not declared: which fields hold one
  # depends on their values.
  profileSecrets = tlsSecrets "client" clientProfiles // tlsSecrets "server" serverProfiles;
  certificates = lib.mapAttrs (name: entry:
    if entry.ca or false
    then throw "idr.sip.gateway.tls.certificates.${name} must be a server certificate."
    else if entry ? certPem
    then entry
    else
      top.idr-lib.certificate {
        inherit name;
        sopsFile = entry.sopsFile or entry;
        recipientMachines = entry.recipientMachines or [];
        ca = false;
      })
  cfg.tls.certificates;
  # Only the gateway's own secrets belong in its runtime directory. Upload
  # credentials can have any name, including one starting with "sip-".
  gatewaySecrets =
    lib.concatMapAttrs (_: app: app.secrets) apps
    // lib.optionalAttrs (cfg.recovery != null) {sip-recovery-key = cfg.recovery.key;}
    // lib.mapAttrs' (name: certificate:
      lib.nameValuePair "sip-tls-${name}" (top.idr-lib.secretSourceOf certificate.certPem))
    certificates;
  staged = lib.getAttrs (lib.attrNames gatewaySecrets) config.idr.secrets // profileSecrets;
  references = lib.attrValues staged;

  # Alerts on the gateway's metrics. Each names the gateway's source: the
  # gateways of other services write the same metrics to the same tenant.
  own = "source=${builtins.toJSON unit}";
  alerts = {
    IdrSipDown = {
      expr = "idr_sip_up{${own}} == 0";
      for = "5m";
      annotations.summary = "The current Kamailio of the SIP gateway {{ $labels.source }} on {{ $labels.machine }} fails its status check.";
    };
    IdrSipStatusStale = {
      expr = "time() - idr_sip_status_time_seconds{${own}} > 120";
      for = "5m";
      annotations.summary = "The SIP gateway {{ $labels.source }} on {{ $labels.machine }} has not written its status for two minutes.";
    };
    # Where the mesh runs the gateway's unit, which a standby does not; by
    # the gateway's mesh ID too, as a workload of another service can have
    # the unit's name.
    IdrSipMetricsMissing = {
      expr = ''label_replace(idr_mesh_workload_active{service=${builtins.toJSON meshId}, workload=${builtins.toJSON unit}} == 1, "source", "$1", "workload", "(.+)") unless on (machine, source) idr_sip_up{${own}}'';
      for = "10m";
      annotations.summary = "The SIP gateway {{ $labels.source }} runs on {{ $labels.machine }}, but its metrics do not arrive.";
    };
    IdrSipNoHealthyInstance = {
      expr = "idr_sip_instances_healthy{${own}} == 0";
      for = "5m";
      annotations.summary = "The SIP gateway {{ $labels.source }} on {{ $labels.machine }} sees no healthy instance of the application {{ $labels.application }}, and answers its new calls with 503.";
    };
    # A registration of any one instance takes the account's calls.
    IdrSipNotRegistered = {
      expr = "max by (source, account, registrar) (idr_sip_registration_registered{${own}}) == 0";
      for = "5m";
      annotations.summary = "No instance of the SIP gateway {{ $labels.source }} is registered as {{ $labels.account }} at {{ $labels.registrar }}.";
    };
    IdrSipTrunkServersDown = {
      expr = "idr_sip_trunk_servers_down{${own}} > 0";
      for = "5m";
      annotations.summary = "The SIP gateway {{ $labels.source }} on {{ $labels.machine }} finds {{ $value }} servers of the trunk {{ $labels.trunk }} down.";
    };
    IdrSipKamailioDown = {
      expr = "idr_sip_kamailio_up{${own}} == 0";
      for = "5m";
      annotations.summary = "The {{ $labels.state }} Kamailio in slot {{ $labels.slot }} of the SIP gateway {{ $labels.source }} on {{ $labels.machine }} does not answer.";
    };
    IdrSipKamailioMemory = {
      expr = "idr_sip_kamailio_shared_memory_used_bytes{${own}} / idr_sip_kamailio_shared_memory_bytes{${own}} > 0.8";
      for = "15m";
      annotations.summary = "The {{ $labels.state }} Kamailio in slot {{ $labels.slot }} of the SIP gateway {{ $labels.source }} on {{ $labels.machine }} uses {{ $value | humanizePercentage }} of its shared memory.";
    };
    IdrSipRecordsWaiting = {
      expr = ''idr_sip_records_oldest_seconds{${own}, upload="true"} > 3600'';
      annotations.summary = "The {{ $labels.kind }} of the SIP gateway {{ $labels.source }} on {{ $labels.machine }} have waited for upload for an hour.";
    };
    # The time also tells of deletions that the counter of a restarted
    # gateway does not show.
    IdrSipRecordsDeleted = {
      expr = "time() - idr_sip_records_deleted_time_seconds{${own}} < 3600 or increase(idr_sip_records_deleted_total{${own}}[1h]) > 0";
      annotations.summary = "The SIP gateway {{ $labels.source }} on {{ $labels.machine }} deleted records to keep its filesystem free, possibly before upload.";
    };
  };
in {
  _class = "service";
  key = toString ./gateway.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.mesh
    top.self.modules.service.telemetry
    recordUnits
    (lib.modules.importApply ./recovery.nix top)
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${stateDirectory}";};})
  ];

  options.idr.sip.gateway = {
    ipsecRules = mkOption {
      type = types.submodule {options = lib.genAttrs ["inbound" "outbound" "outboundLocal"] (_: mkOption {type = types.listOf portRule;});};
      readOnly = true;
      description = "The attachment rules for this gateway's signaling and negotiated media, to include in the IPsec gateway's declaration.";
    };
    privateAddresses = mkOption {
      type = types.listOf unicastAddress;
      default = [];
      example = ["10.60.0.10" "fd12:3456:789a::10"];
      description = ''
        Local addresses on the private carrier network, at most one per family.
        The gateway binds and advertises these for signaling and media. An empty
        list selects the public addresses published by the mesh.
      '';
    };
    udp.port = mkOption {
      type = types.nullOr types.port;
      default = 5060;
      description = "Public port for SIP over UDP; `null` disables UDP.";
    };
    tcp.port = mkOption {
      type = types.nullOr types.port;
      default = 5060;
      description = "Public port for SIP over TCP; `null` disables TCP.";
    };
    tls = {
      port = mkOption {
        type = types.port;
        default = 5061;
        description = "Public port for SIP over TLS, offered when the gateway has a certificate, from `certificates` or a server profile.";
      };
      clientProfiles = mkOption {
        type = types.attrsOf tlsProfileType;
        default = {};
        description = "Kamailio's TLS client parameters by profile name, which a trunk over TLS selects by `tlsProfile`. Trunks to one host select the same profile. The gateway sets `server_id`, and defaults that a parameter replaces: `server_name` the trunk's host, `verify_certificate` and `require_certificate` on, `ca_list` the system's CAs, `method` TLSv1.2+.";
      };
      serverProfiles = mkOption {
        type = types.attrsOf tlsProfileType;
        default = {};
        description = "Native Kamailio TLS server settings keyed by SNI hostname, wildcard hostname, or default. File parameters take secrets.";
      };
      certificates = mkOption {
        type = top.idr-lib.types.certificates;
        default = {};
        example = lib.literalExpression ''[top.config.idr.secrets.tls-sip.certificate]'';
        description = ''
          Gateway certificates declared through `idr.secrets`, or JSON SOPS
          files by certificate name. The name that a client
          asks for chooses the certificate, the first by name otherwise. Server
          profiles may also provide a gateway certificate. The gateway's
          machine reads them.
        '';
      };
    };
    wss.port = mkOption {
      type = types.nullOr types.port;
      default = null;
      example = 8443;
      description = ''
        Public port for SIP over secure WebSocket, for browsers, with the TLS
        certificate, from `certificates` or a server profile; `null` offers
        none.
      '';
    };
    emergencyNumbers = mkOption {
      type = types.listOf (types.strMatching "[A-Za-z0-9+*#._-]+");
      default = [];
      example = ["112" "110"];
      description = ''
        Emergency numbers, as the called user of a call in its Request-URI
        and To, exactly; a `*` is part of the number. Calls to them always go
        through: beyond the `maxCalls` of trunks, client groups and
        applications, to numbers outside a trunk's `outboundNumbers`, and
        from phones at addresses that the gateway ignores for `protection`,
        which can go on in those calls while their other requests stay
        ignored. Such an address that fails to authenticate starts no more of
        these calls for the rest of its ban.
      '';
    };
    transcoding = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Whether the gateway converts a call's media when the caller offers no
        codec that both sides take, to the codecs that the called side takes:
        its `codecs`, or its application's. Converted calls cost CPU on the
        gateway; others pass as they come. Sides without `codecs` take any
        codec, as offered.
      '';
    };
    trunkChecks = {
      interval = mkOption {
        type = types.ints.positive;
        default = 30;
        description = ''
          Seconds between the SIP OPTIONS that the gateway sends to each server
          of a trunk with SRV records (`port = null`) that takes outbound
          calls, unless the trunk has `checks = false`. Any reply is an
          answer.
        '';
      };
      failures = mkOption {
        type = types.ints.positive;
        default = 2;
        description = ''
          Checks in a row without an answer after which calls skip a trunk's
          server, until it answers one. Calls try every server when none
          answers.
        '';
      };
    };
    dialogTimeout = mkOption {
      # DIALOG_TIMEOUT recognizes failed pings by their ten-second lifetime.
      # A restored dialog's lifetime includes time before its last refresh.
      type = types.ints.between 11 2147483647;
      default = 43200;
      description = ''
        Seconds Kamailio tracks a SIP dialog. In-dialog requests from either
        endpoint reset the timer. Media and the gateway's own keepalives
        leave it running.
      '';
    };
    drainLimit = mkOption {
      type = types.nullOr types.ints.positive;
      default = 86400;
      example = 3600;
      description = ''
        Seconds for which a replaced Kamailio keeps serving the connections
        of phones, browsers and providers that it had; then it stops, and
        they connect to the new one. It stops earlier once they have closed.
        A deployment does not wait for it. `null` sets no limit.
      '';
    };
    replicas.psk = mkOption {
      type = types.nullOr top.idr-lib.types.secret;
      default = null;
      description = ''
        WireGuard preshared key between the gateway's instances on different
        machines, as a runtime secret reference or a secret source. With it,
        the instances share the registrations of phones over the mesh, and a
        call to a phone goes through the instance that it registered with;
        without it, each instance knows only its own phones.
      '';
    };
    mediaPorts = {
      from = mkOption {
        type = types.port;
        default = 20000;
        description = "First public port for media.";
      };
      to = mkOption {
        type = types.port;
        default = 29999;
        description = "Last public port for media. An audio call uses four ports.";
      };
    };
    rtpengine.settings = mkOption {
      type = types.attrsOf (types.attrsOf (types.oneOf [types.bool types.int types.float types.str]));
      default = {};
      example = {
        rtpengine = {
          timeout = 120;
          silent-timeout = 7200;
        };
      };
      description = ''
        rtpengine's configuration file as INI sections and options. Put daemon
        options under `rtpengine`. IDR sets the media interfaces and ports,
        control sockets, callback, recording spool and call-state handover.
        Use public values and paths to files readable by rtpengine.
      '';
    };
    kamailioPorts.from = mkOption {
      type = types.ints.between 1 65456;
      default = 64919;
      description = "First of the 80 ports of Kamailio's generations inside the gateway, which the gateway's public ports lead to: 10 for each of eight.";
    };
    protection = {
      requestsPerSecond = mkOption {
        type = types.ints.positive;
        default = 30;
        description = "SIP request rate limit per source IP. The gateway drops excess requests. Trunks' explicit sources and the resolved addresses of unregistered trunks with automatic sources are exempt.";
      };
      authFailures = mkOption {
        type = types.ints.positive;
        default = 5;
        description = "Wrong passwords of known users within 10 minutes after which the gateway ignores an address for `banTime`. The same trunks' addresses are exempt as for `requestsPerSecond`.";
      };
      banTime = mkOption {
        type = types.ints.positive;
        default = 3600;
        description = "Duration in seconds of a ban triggered by `authFailures`.";
      };
    };
    keepFree = mkOption {
      type = types.ints.between 0 99;
      default = 10;
      description = ''
        Percent of the filesystem holding the call records that the gateway
        keeps free for its records, as while their remote does not take them or
        none is set: below it, the oldest complete CDR files, captures and
        recordings go, also those not uploaded, each with a line in the
        gateway's log. 0 keeps them all.
      '';
    };
    cdrs = {
      enable = lib.mkEnableOption ''
        call detail records: a JSON line for each call that the gateway passes
        to a party, once it ends, in files that rotate
      '';
      directory = recordsDirectory "cdrs";
      rotation = rotationOption "CDRs";
      upload = uploadOption "CDR files";
      s3 = s3Option "CDR files";
    };
    captures = {
      enable = lib.mkEnableOption ''
        captures of the gateway's SIP messages, decrypted, as pcap files that
        rotate
      '';
      media = mkOption {
        type = types.bool;
        default = false;
        description = "Whether the captures also have the calls' media, as it passes the gateway's interfaces, in files of their own.";
      };
      directory = recordsDirectory "captures";
      rotation = rotationOption "captures";
      upload = uploadOption "capture files";
      s3 = s3Option "capture files";
    };
    recordings = {
      directory = recordsDirectory "recordings";
      fileName = mkOption {
        type = types.addCheck types.str (name: lib.all (part: lib.hasInfix part name) ["%c" "%t" "%H" "%M" "%S"] && !(lib.hasPrefix "/" name) && !(lib.hasPrefix "." name) && !(lib.hasInfix "/." name) && lib.all safeNamePart (lib.splitString "/" name));
        default = "%Y-%m-%d/%H%M%S-%{party}-%c-%t";
        example = "%{application}/%Y/%m/%d/%H%M%S-%{caller}-%{called}-%c-%t";
        description = ''
          Name of a call's recording in `directory`, without its extension,
          in the recording daemon's `output-pattern` syntax, in UTC: `%Y`,
          `%m`, `%d`, `%H`, `%M`, `%S` for the time when the recording
          starts, `%c` for the call's Call-ID, `%t` for `mix`, `%%` for `%`,
          and `%{application}`, `%{party}`, `%{direction}`, `%{caller}`,
          `%{called}` for the call's application, trunk or client group,
          `inbound` or `outbound`, and numbers, escaped as in URIs. `%c`,
          `%t`, `%H`, `%M` and `%S` are required. `/` makes directories, and
          `%c`, `%{caller}` and `%{called}` share theirs with other text. A
          recording that goes on in a new file, after rtpengine or the
          recording daemon is replaced, has a name of its own. A recorded call
          whose Call-ID or numbers would make a name longer than 255 bytes
          gets 400.
        '';
      };
      format = mkOption {
        type = types.enum ["wav" "mp3"];
        default = "wav";
        description = "Audio format of the recordings.";
      };
      upload = uploadOption "recordings";
      s3 = s3Option "recordings";
    };
    packages = {
      kamailio = mkOption {
        type = types.package;
        default = top.self.packages.${system}.kamailio;
        defaultText = "idr's Kamailio package";
        description = "Kamailio package; it needs the jwt, jansson and websocket modules, ndb_redis for CDRs, and checks of TLS servers' names, as idr's build has.";
      };
      rtpengine = mkOption {
        type = types.package;
        default = top.self.packages.${system}.rtpengine;
        defaultText = "idr's rtpengine package";
        description = "rtpengine package; recordings need its recording daemon, and idr's patch of both for recording without the kernel module.";
      };
      valkey = mkOption {
        type = types.package;
        default = pkgs.valkey;
        defaultText = lib.literalExpression "pkgs.valkey";
        description = "Valkey package, which keeps rtpengine's calls for a restarted rtpengine; Redis works too.";
      };
    };
    apps = mkOption {
      type = types.attrsOf types.raw;
      default = {};
      internal = true;
      description = "Applications that the gateway serves, by mesh ID, as their modules declare them.";
    };
  };

  config = {
    idr.sip.gateway.ipsecRules = {
      inbound = lib.unique (map (entry: {inherit (entry) proto port;}) publicPorts ++ [mediaRule]);
      outbound = lib.unique (map trunkDestination (lib.attrValues trunks) ++ clientDestinations);
      outboundLocal =
        [mediaRule]
        ++ lib.optional (cfg.udp.port != null && lib.any (client: client.transports == null || lib.elem "udp" client.transports) (lib.attrValues clients)) {
          proto = "udp";
          port = cfg.udp.port;
        };
    };
    assertions = [
      {
        assertion = reservedRtpengineSettings == [];
        message = "idr.sip.gateway.rtpengine.settings of ${unit}: these settings are reserved by IDR's call handover: ${lib.concatStringsSep ", " reservedRtpengineSettings}.";
      }
      {
        assertion = lib.allUnique (map ipv6 cfg.privateAddresses);
        message = "idr.sip.gateway.privateAddresses supports one local address per IP family.";
      }
      {
        assertion = cfg.mediaPorts.from < cfg.mediaPorts.to;
        message = "idr.sip.gateway.mediaPorts.from must be below mediaPorts.to.";
      }
      {
        assertion = lib.allUnique (map setId setKeys);
        message = "Two sets of SIP trunk sources have the same hash; change the sources of one of them.";
      }
      {
        assertion = lib.allUnique (map setOf appIds);
        message = "Two SIP applications' IDs have the same hash; change the ID of one of them.";
      }
      {
        assertion = lib.all (set: lib.length (lib.unique (map (trunk: trunks.${trunk}.calledNumber) set.inbound)) <= 1) (lib.attrValues sets);
        message = "SIP trunks with the same sources must take the called number from the same header (calledNumber). Automatic sources group trunks by registered account or, without registration, by host.";
      }
      {
        assertion = let
          claims = lib.concatLists (lib.mapAttrsToList (id: set:
            lib.concatMap (trunk: let
              numbers = trunks.${trunk}.numbers;
            in
              map (number: "${id}/${number}") (
                if numbers == []
                then ["*"]
                else numbers
              ))
            set.inbound)
          sets);
        in
          lib.allUnique claims;
        message = "SIP trunks with the same sources must not share numbers or prefixes, and at most one may take all numbers. Automatic sources group trunks by registered account or, without registration, by host.";
      }
      {
        assertion = lib.allUnique (lib.concatMap (client:
          map (user: "${client.domain}/${user}") (
            if client.users == []
            then ["*"]
            else client.users
          )) (lib.attrValues clients));
        message = "SIP client groups on the same domain must not share users, and at most one of them may take all users.";
      }
      {
        assertion =
          lib.allUnique (lib.concatMap (client:
              lib.optionals (client.authentication != null) (lib.concatLists (lib.mapAttrsToList (user: credentials: map (name: "${client.domain}/${name}") ([user] ++ credentials.numbers)) client.authentication.users))) (lib.attrValues clients));
        message = "SIP client groups on the same domain must not authenticate the same user, and users' names and numbers on a domain must all differ.";
      }
      {
        # In-band DTMF is converted.
        assertion = cfg.transcoding || lib.all (party: party.dtmf != "inband") (lib.attrValues (trunks // clients));
        message = "SIP trunks and client groups with dtmf = \"inband\" need idr.sip.gateway.transcoding.";
      }
      {
        assertion = lib.all (party: inbandCodecs party apps.${party.app} != "") (lib.attrValues (trunks // clients));
        message = "A SIP trunk or client group with dtmf = \"inband\" must take a codec that its application takes too and that the gateway converts: " + lib.concatStringsSep ", " transcodable + ".";
      }
      {
        # Without transcoding, a call needs a codec that both legs take.
        assertion = cfg.transcoding || lib.all (party: party.codecs == null || apps.${party.app}.codecs == null || speech (shared party.codecs apps.${party.app}.codecs) != []) (lib.attrValues (trunks // clients));
        message = "Without idr.sip.gateway.transcoding, each SIP trunk and client group must take a codec that its application takes too.";
      }
      {
        assertion = lib.all (party: party.codecs == null || speech party.codecs != []) (lib.attrValues (apps // trunks // clients));
        message = "The codecs of SIP applications, trunks and client groups must name a codec of speech, not only telephone-event or CN.";
      }
      {
        # Tokens name any user, so their registrations go to one group.
        assertion = lib.allUnique (map (client: lib.toLower client.domain) (lib.filter (client: client.registration && client.authentication != null && client.authentication.oidc != null) (lib.attrValues clients)));
        message = "Only one SIP client group on a domain may register users of OpenID tokens.";
      }
      {
        # Browsers encrypt media with DTLS-SRTP only.
        assertion = lib.all (client: lib.elem "dtls" client.mediaEncryption) wssClients;
        message = "SIP client groups over WebSocket (wss) need \"dtls\" in mediaEncryption.";
      }
      {
        # The ports of Kamailio's generations are not media's.
        assertion = cfg.mediaPorts.to < cfg.kamailioPorts.from || cfg.mediaPorts.from > cfg.kamailioPorts.from + 79;
        message = "idr.sip.gateway.mediaPorts must leave out the 80 ports from idr.sip.gateway.kamailioPorts.from.";
      }
      {
        # Nor the gateway's: a generation that drains sends from its own.
        # Nor the mesh's 5060 and 5061, which lead to Kamailio too.
        assertion = lib.all (port: port == null || port < cfg.kamailioPorts.from || port > cfg.kamailioPorts.from + 79) [cfg.udp.port cfg.tcp.port tlsPort wssPort 5060 5061];
        message = "The ports of idr.sip.gateway's listeners, and 5060 and 5061, must leave out the 80 ports from idr.sip.gateway.kamailioPorts.from.";
      }
      {
        assertion = cfg.wss.port == null || serverIdentity;
        message = "idr.sip.gateway.wss.port requires a TLS server identity.";
      }
      {
        assertion = lib.all (trunk: trunk.tlsProfile == null || (trunk.transport == "tls" && builtins.hasAttr trunk.tlsProfile clientProfiles)) (lib.attrValues trunks);
        message = "Each selected SIP trunk tlsProfile must name a gateway TLS client profile and use TLS transport.";
      }
      {
        # Kamailio's connections to a host share its profile.
        assertion = lib.all (group: lib.length (lib.unique (map (trunk: trunk.tlsProfile) group)) == 1) (lib.attrValues (lib.groupBy (trunk: trunk.host) (lib.attrValues tlsTrunks)));
        message = "SIP trunks over TLS to the same host must select the same tlsProfile.";
      }
      {
        assertion =
          lib.allUnique (map lib.toLower (lib.attrNames cfg.tls.serverProfiles))
          && lib.all (name: name == "default" || builtins.match "(\\*\\.)?[A-Za-z0-9.-]+" name != null) (lib.attrNames serverProfiles)
          && lib.all (profile: !(profile ? server_id) && !(profile ? server_name)) (lib.attrValues serverProfiles)
          && lib.all (profile: !(profile ? server_id)) (lib.attrValues clientProfiles)
          && lib.all (profile: lib.all (key: builtins.match "[a-z][a-z0-9_]*" key != null) (lib.attrNames profile)) (lib.attrValues clientProfiles ++ lib.attrValues serverProfiles);
        message = "The SIP gateway manages TLS server_id and server profile names. Use a hostname, wildcard or default for each server profile.";
      }
      {
        assertion = lib.all (profile: lib.intersectLists refusedTlsParameters (lib.attrNames profile) == []) (lib.attrValues clientProfiles ++ lib.attrValues serverProfiles);
        message = "idr.sip.gateway's TLS profiles take Kamailio's parameters by their full names (method, verify_certificate, require_certificate, certificate, private_key, ca_list) and no private_key_password: give private_key decrypted, as a secret.";
      }
      {
        assertion = lib.all (profile: (profile ? certificate) == (profile ? private_key)) (lib.attrValues clientProfiles ++ lib.attrValues serverProfiles);
        message = "Each of idr.sip.gateway's TLS profiles takes certificate and private_key together or neither.";
      }
      {
        # The gateway lists the files to stage a line each, path and name.
        assertion = lib.all (secret: builtins.match "[^ \n]*" (toString secret.path) != null) references;
        message = "The files of idr.sip.gateway's secrets, as those of its TLS profiles, need paths without spaces and line breaks.";
      }
      {
        assertion = lib.allUnique (lib.mapAttrsToList (_: trunk: "${trunk.app}/${trunk.domain}") (lib.filterAttrs (_: isOutbound) trunks));
        message = "An application's outbound SIP trunks need different domains.";
      }
      {
        assertion = lib.all (account: let
          members = lib.filter (trunk: accountOf trunk == account) (lib.attrValues registering);
        in
          lib.length (lib.unique (map (trunk: {
              registration = trunk.registration // {domain = lib.toLower trunk.registration.domain;};
              sources = sourceKey trunk;
            })
            members))
          == 1) (lib.unique (map accountOf (lib.attrValues registering)));
        message = "SIP trunks that register the same provider account need the same registration and sources.";
      }
      {
        # The registered address is on this listener.
        assertion = lib.all (trunk: offers trunk.transport) (lib.attrValues registering);
        message = "The transport of a SIP trunk with a registration needs a port on the gateway.";
      }
      {
        assertion =
          lib.all (client: client.transports == null || lib.all offers client.transports) (lib.attrValues clients)
          # Without a TLS port, outbound TLS still has a socket.
          && lib.all (trunk: (trunk.transport == "tls" && !(isInbound trunk)) || offers trunk.transport) (lib.attrValues trunks);
        message = "Every transport listed for a SIP client group, and the transport of each SIP trunk, must have a port on the gateway. Only a trunk with transport = \"tls\" and direction = \"outbound\" needs none.";
      }
      {
        assertion = lib.all (kind: cfg.${kind}.s3 == null || cfg.${kind}.upload == null) (lib.attrNames kinds);
        message = "idr.sip.gateway's cdrs, captures and recordings each take s3 or upload, not both.";
      }
      {
        # rclone builds the remote from its backend.
        assertion = lib.all (kind: cfg.${kind}.upload == null || cfg.${kind}.upload.remote ? type) (lib.attrNames kinds);
        message = "The upload remote of idr.sip.gateway's cdrs, captures and recordings needs rclone's backend `type`.";
      }
    ];

    idr.mesh = {
      # The gateway's instances on other machines, which share registrations.
      peers = lib.mkMerge [
        (lib.mkIf (cfg.replicas.psk != null) {
          ${config.idr.mesh.id} = {
            inherit (cfg.replicas) psk;
            inbound = top.idr-lib.portRules signalling;
          };
        })
        # The applications' modules give their keys.
        (lib.genAttrs appIds (_: {
          inbound = top.idr-lib.portRules (signalling ++ [mediaRule]);
        }))
      ];
      # A changed mediaPorts withdraws the grant of the ports that calls in
      # progress keep. The flows that an application started for them go on.
      firewall.input = "meta l4proto udp ct state established accept";
      units = ["rtpengine" "valkey" "recording"];
      leases = lib.attrNames registrations;
    };
    idr.network = {
      # Both Kamailio and rtpengine bind the workload's mesh address.
      restartOnAddressChange = lib.mkDefault true;
      restartUnitsOnAddressChange = ["rtpengine"];
      links.physical.publish = lib.optionalAttrs (!private) (signallingPorts
        // {
          sip-media = mediaRule // {sources = lib.mkDefault top.idr-lib.allNetworks;};
        });
      nftables.tables.sip_private = lib.mkIf private {
        family = "inet";
        content =
          lib.concatMapStrings privateInput cfg.privateAddresses
          + ''
            chain input {
              type filter hook input priority filter; policy accept;
              ${lib.concatMapStringsSep "\n" (ip: let
              family =
                if ipv6 ip
                then "ip6"
                else "ip";
            in "${family} daddr ${ip} jump private_${family}")
            cfg.privateAddresses}
            }
          '';
      };
      # Media goes to any address and port that a party offers, and the gateway
      # reaches trunks and resolves their names.
      dns.upstream = lib.mkIf (!private) (lib.mkDefault "physical");
      links.physical.routes = lib.mkIf (!private) (top.idr-lib.uplinkRoutes (top.idr-lib.portRules (
        [
          {
            proto = "udp";
            port = {
              from = 1024;
              to = 65535;
            };
          }
        ]
        # Trunks on lower ports.
        ++ lib.mapAttrsToList (_: trunk: {
          proto = "udp";
          inherit (trunk) port;
        }) (lib.filterAttrs (_: trunk: trunk.transport == "udp" && trunk.port != null && trunk.port < 1024) trunks)
        # Trunks that DNS names by SRV records, on any port.
        ++ lib.optional (lib.any (trunk: trunk.transport == "udp" && trunk.port == null) (lib.attrValues trunks)) {
          proto = "udp";
          port = {
            from = 1;
            to = 1023;
          };
        }
        ++ map trunkDestination (lib.filter (trunk: trunk.transport != "udp") (lib.attrValues trunks))
        ++ clientDestinations
      )));
    };

    # Written with the status.
    idr.telemetry.metrics.sip = {
      format = "prometheus";
      file = "/run/${runtimeDirectory}/metrics.prom";
    };
    idr.telemetry.alerts.idr-sip.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;

    idr.secrets = gatewaySecrets;
    idr.secrets-used = lib.attrValues profileSecrets;

    configData = {
      "gateway.json".text = builtins.toJSON data;
      "gateway.cfg".text = gatewayCfg;
      "kamailio.cfg".source = ./kamailio.cfg;
      "rtpengine.conf".text = rtpengineConfig;
      "secrets".text = lib.concatStrings (lib.mapAttrsToList (name: secret: "${toString secret.path} ${name}\n") staged);
    };

    process.argv = [supervisor "run" directory];

    systemd.service = let
      targets = map (secret: secret.reloadTarget) references;
      copySecrets = "+${supervisor} secrets ${directory}";
    in {
      # Every change reloads: the supervisor applies it to the running gateway.
      reloadIfChanged = true;
      restartTriggers = publicBindings ++ [config.configData."gateway.json".text config.configData."gateway.cfg".text config.configData.secrets.text (builtins.hashFile "sha256" ./kamailio.cfg)];
      wants = targets ++ ["${unit}-switch.service"] ++ lib.optional captureMedia "${unit}-capture.service";
      after = targets ++ ["${unit}-rtpengine.service"];
      unitConfig.ReloadPropagatedFrom = targets;
      # Lookups give up after a second for each resolver: Kamailio's workers
      # wait for those of calls to trunks, and resolvers that do not answer
      # would hold up the other calls' messages behind them.
      environment.RES_OPTIONS = "timeout:1 attempts:1";
      serviceConfig = {
        RuntimeDirectory = runtimeDirectory;
        RuntimeDirectoryMode = "0700";
        StateDirectory = stateDirectory;
        ExecStartPre = [copySecrets];
        ExecReload = [copySecrets "${supervisor} reload ${directory}"];
        ExecStop = "${supervisor} stop ${directory}";
        # Kamailio calls chown on its PID file as it daemonizes.
        SystemCallFilter = config.idr.preset.systemCallFilter ++ ["@chown"];
        AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
        LimitNOFILE = 65536;
        # Also when the supervisor exits to see leases that appeared after
        # it started.
        Restart = "always";
        RestartSec = 2;
      };
    };

    # Root in the gateway's network namespace, outside the workload: sends new
    # traffic to the Kamailio generation that the supervisor names.
    idr.preset.units.switch.enable = false;
    systemd.services.switch = {
      description = "Kamailio generation switch of the SIP gateway ${unit}";
      requires = ["idr-mesh-netns@${unit}.service"];
      after = ["idr-mesh-netns@${unit}.service"];
      partOf = ["${unit}.service"];
      # A deployment's reload of the gateway needs the running switch: it is
      # replaced after the reload.
      stopIfChanged = false;
      serviceConfig = hardening.network {
        ExecStart = "${supervisor} switch ${directory} /run/${runtimeDirectory}";
        NetworkNamespacePath = "/run/idr-mesh-netns/${unit}/namespace";
        RuntimeDirectory = "${runtimeDirectory}-switch";
        RuntimeDirectoryMode = "0755";
        DynamicUser = false;
        # The gateway reads the applied generation from this directory.
        UMask = "0022";
        CapabilityBoundingSet = ["CAP_NET_ADMIN" "CAP_DAC_READ_SEARCH"];
        Restart = "always";
        RestartSec = 2;
      };
    };

    systemd.services.rtpengine = {
      description = "rtpengine of the SIP gateway ${unit}";
      # A change starts a new rtpengine, which takes the calls over; a
      # restarted one takes them back from Valkey, with their ports.
      restartTriggers = publicBindings ++ [(builtins.toJSON cfg.mediaPorts) rtpengineConfig] ++ lib.optional private (builtins.toJSON cfg.privateAddresses);
      reloadIfChanged = true;
      stopIfChanged = false;
      wants = ["${unit}-valkey.service"];
      after = ["${unit}-valkey.service"];
      serviceConfig = {
        ExecStart = "${rtpengineLauncher} run ${directory} ${lib.getExe cfg.packages.rtpengine}";
        ExecReload = "${rtpengineLauncher} reload ${directory} ${lib.getExe cfg.packages.rtpengine}";
        ExecStop = "${rtpengineLauncher} stop";
        DynamicUser = true;
        User = mediaUser;
        # rtpengine exits on SIGHUP without closing its calls' DTLS sessions.
        KillSignal = "SIGHUP";
        RuntimeDirectory = "${runtimeDirectory}-rtpengine";
        # Recorded calls' metadata, with their SDP, only for the recording
        # daemon, one of its group.
        UMask = "0027";
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
        LimitNOFILE = 65536;
        Restart = "always";
        RestartSec = 2;
      };
    };

    # The calls of rtpengine, for the next rtpengine: in memory, and in its
    # runtime directory while it restarts. Valkey and Redis both have
    # redis-server.
    systemd.services.valkey = lib.mkIf (cfg.recovery == null) {
      description = "Valkey of the SIP gateway ${unit}";
      stopIfChanged = false;
      serviceConfig = {
        ExecStart = "${lib.getExe' cfg.packages.valkey "redis-server"} --bind 127.0.0.1 --port 6379 --protected-mode yes --save '' --notify-keyspace-events KEA --shutdown-on-sigterm save --appendonly no --dir /run/${runtimeDirectory}-valkey --dbfilename calls.rdb";
        # The snapshot of a clean stop goes once Valkey has loaded it: after a
        # crash, Valkey starts empty, not from an older snapshot, which would
        # bring back old calls and dialogs, and name another database than
        # rtpengine's for its calls. A start that fails keeps it. Valkey
        # answers LOADING while it reads a large one.
        ExecStartPost = "${lib.getExe (pkgs.callPackage ./valkey-loaded {})} /run/${runtimeDirectory}-valkey/calls.rdb";
        TimeoutStartSec = 120;
        RuntimeDirectory = "${runtimeDirectory}-valkey";
        RuntimeDirectoryPreserve = "restart";
        Restart = "always";
        RestartSec = 2;
      };
    };
  };
}
