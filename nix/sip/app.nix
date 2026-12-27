# An application served by SIP gateways: how the gateways reach it over the mesh,
# and the trunks and clients that each gateway connects it to.
top: {
  config,
  lib,
  options,
  ...
}: let
  inherit (lib) mkOption types;
  common = import ./options.nix {inherit lib;};
  sourceList = types.listOf (types.addCheck types.str top.idr-lib.ip.isNetwork);
  app = config.idr.sip;
  meshId = config.idr.mesh.id;
  meshPrefix = config.idr.mesh.ipv6Prefix;
  secretSource = top.idr-lib.types.secretSource;
  defaultSipPort = transport:
    if transport == "tls"
    then 5061
    else 5060;
  # The application's settings that a gateway may override: it gets its own
  # copy of them.
  overridable = ["transport" "addresses" "mediaEncryption" "codecs" "t38" "authentication" "health" "pings" "maxCalls" "recording"];
  # Numbers, and prefixes of numbers that end in `*`, as long as the gateway
  # looks prefixes up.
  numberPatterns = types.listOf (types.strMatching "[A-Za-z0-9+*#._-]*[A-Za-z0-9+#._-]|[A-Za-z0-9+*#._-]{0,64}[*]");

  credentials = what:
    types.submodule {
      options = {
        username = mkOption {
          type = types.nonEmptyStr;
          description = "User name that the gateway authenticates as to ${what}.";
        };
        password = mkOption {
          type = secretSource;
          description = "Secret source of the password. The gateway's machine reads it.";
        };
      };
    };

  providerCredentials = types.submodule {
    options = {
      username = mkOption {
        type = types.nonEmptyStr;
        description = "User name that the gateway authenticates as to the provider.";
      };
      password = mkOption {
        type = secretSource;
        description = "Secret source of the password. The gateway's machine reads it.";
      };
      realm = mkOption {
        type = types.nullOr types.nonEmptyStr;
        default = null;
        description = "Realm whose challenges the gateway answers; any when `null`.";
      };
    };
  };

  # A client group's users, and the secret source of a user's password or
  # hash, if any.
  clientUsers = client:
    if client.authentication == null
    then {}
    else client.authentication.users;
  clientSecret = credentials:
    if credentials.password != null
    then credentials.password
    else if credentials.ha1 != null && !builtins.isString credentials.ha1
    then credentials.ha1
    else null;

  # The credentials that a trunk registers with, if it registers.
  registrationCredentials = trunk:
    if trunk.registration == null
    then null
    else if trunk.registration.authentication != null
    then trunk.registration.authentication
    else trunk.authentication;

  trunk = types.submodule ({config, ...}: {
    options = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Connect this trunk to the application through the gateway.";
      };
      host = mkOption {
        type = types.strMatching "[A-Za-z0-9.:-]+";
        example = "sip.provider.example";
        description = "The provider's SIP server, as a name or IP address.";
      };
      transport = mkOption {
        type = types.enum ["udp" "tcp" "tls"];
        default = "udp";
        description = ''
          Transport to the provider. The gateway needs a port for it, except
          for `"tls"` on a trunk that only places calls. With `"tls"`, the
          gateway checks the provider's certificate against the system's CAs.
        '';
      };
      tlsProfile = mkOption {
        type = types.nullOr common.partyName;
        default = null;
        description = "Gateway TLS client profile for connections to this trunk. The default verifies the provider using the system CA bundle.";
      };
      port = mkOption {
        type = types.nullOr types.port;
        default = defaultSipPort config.transport;
        defaultText = lib.literalMD "5061 with TLS, else 5060";
        description = "The provider's port; `null` looks up DNS SRV records of `host`.";
      };
      domain = mkOption {
        type = types.strMatching "([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?";
        default = config.host;
        defaultText = lib.literalExpression "host";
        description = ''
          Domain that the application calls to reach this trunk, as in
          `sip:<number>@<domain>`. It resolves to the gateway in the application's
          view, so by default the application keeps the provider's address.
          Required when `host` is an IP address.
        '';
      };
      requestUriDomain = mkOption {
        type = types.strMatching "[A-Za-z0-9.:-]+";
        default = config.host;
        defaultText = lib.literalExpression "host";
        description = "Provider-facing Request-URI host. The gateway routes the packet using host and port.";
      };
      identityDomain = mkOption {
        type = types.strMatching "[A-Za-z0-9.:-]+";
        default = config.host;
        defaultText = lib.literalExpression "host";
        description = "Host in the provider-facing From and P-Asserted-Identity URIs.";
      };
      direction = mkOption {
        type = types.enum ["inbound" "outbound" "both"];
        default = "both";
        description = "Calls that the trunk carries: from the provider (`inbound`), to it (`outbound`), or `both`.";
      };
      numbers = mkOption {
        type = numberPatterns;
        default = [];
        example = ["+4930123456" "+4930124*"];
        description = ''
          Called numbers of inbound calls that go to this application, and
          prefixes of them that end in `*`; all of the trunk's calls when
          empty. A number wins over prefixes, and a longer prefix over a
          shorter one. Trunks with the same sources must not share numbers
          or prefixes. With `sources = "auto"`, registration groups trunks
          by provider account and other trunks share a group by host.
        '';
      };
      outboundNumbers = mkOption {
        type = numberPatterns;
        default = [];
        example = ["+4930*" "+4989123456"];
        description = ''
          Numbers that the application may call through the trunk, and
          prefixes of them that end in `*`; calls to others get 403. Any
          number when empty. Calls to `idr.sip.gateway.emergencyNumbers` always
          go through. With a list, the To of the application's calls must
          have the called number, the provider gets no P-Called-Party-ID, the
          application transfers calls (REFER) only to these numbers, without
          URI headers, and its redirects of the provider's calls get 480.
        '';
      };
      maxCalls = common.maxCalls "the trunk";
      calledNumber = mkOption {
        type = types.enum ["requestUri" "to" "pCalledPartyId"];
        default =
          if config.registration == null
          then "requestUri"
          else "to";
        defaultText = lib.literalMD ''`"to"` with `registration`, else `"requestUri"`'';
        description = ''
          Where the provider puts the called number of inbound calls: the
          Request-URI, the To header or P-Called-Party-ID. The application
          gets it in the Request-URI.
        '';
      };
      sources = mkOption {
        type = types.either (types.enum ["auto"]) sourceList;
        default = "auto";
        example = ["192.0.2.0/27" "2001:db8:5::/48"];
        description = ''
          Addresses or networks the provider may send SIP requests from,
          including requests during a call. `"auto"` uses the addresses of
          `host` and, with `port = null`, its DNS SRV targets. A nonempty
          list replaces those addresses.
        '';
      };
      mediaEncryption = common.mediaEncryption "the provider";
      codecs = common.codecs "the provider";
      t38 = common.t38 "the provider";
      dtmf = common.dtmf "the provider";
      authentication = mkOption {
        type = types.nullOr providerCredentials;
        default = null;
        description = ''
          Credentials that the gateway answers the provider's challenges to
          outbound calls with. When `null`, the challenges go back to the
          application, which answers with its own credentials.
        '';
      };
      registration = mkOption {
        type = types.nullOr (types.submodule {
          options = {
            user = mkOption {
              type = types.nullOr types.nonEmptyStr;
              default = null;
              example = "4930123456";
              description = "User of the account that the gateway registers, `sip:<user>@<domain>`; the user name of the credentials when `null`.";
            };
            domain = mkOption {
              type = types.nullOr types.nonEmptyStr;
              default = null;
              description = "Domain of the account that the gateway registers; `host` when `null`.";
            };
            authentication = mkOption {
              type = types.nullOr providerCredentials;
              default = null;
              description = "Credentials for the registrar's challenges; the trunk's `authentication` when `null`.";
            };
            expires = mkOption {
              type = types.ints.between 60 2147483647;
              default = 600;
              description = "Seconds that a registration lasts; the gateway renews it before then.";
            };
          };
        });
        default = null;
        example = lib.literalExpression "{ }";
        description = ''
          A registration that the gateway keeps up at the provider's `host`, for
          providers that send calls only to a registered address. One instance
          of the gateway registers at a time, and another takes over when it
          stops. The gateway checks the source of calls to the registered
          contact too. Trunks with the same provider account must have the
          same registration.
        '';
      };
      pings = common.pings "the provider";
      checks = mkOption {
        type = types.bool;
        default = true;
        example = false;
        description = ''
          Whether the gateway checks the servers that the trunk's SRV records
          name, with `port = null`, for its outbound calls: it sends each one
          SIP OPTIONS as `idr.sip.gateway.trunkChecks` sets, and calls skip
          those that do not answer, unless none does. Any reply is an answer.
          Turn it off for providers that do not want OPTIONS outside calls.
        '';
      };
      recording = common.recording "the trunk";
      fromUser = mkOption {
        # The user part of a SIP URI.
        type = types.nullOr (types.strMatching "([A-Za-z0-9.!~*'()&=+$/_-]|%[0-9A-Fa-f]{2})+");
        default = null;
        example = "198";
        description = "The From of outbound calls, `sip:<fromUser>@<identityDomain>`, for providers that accept only their account; the application's caller then goes in P-Asserted-Identity (`callerId = \"pai\"`). When `null`, the caller at `identityDomain`.";
      };
      callerId = mkOption {
        type = types.enum ["from" "pai" "both"];
        default =
          if config.fromUser == null
          then "from"
          else "pai";
        defaultText = lib.literalMD ''`"pai"` with `fromUser`, else `"from"`'';
        description = ''
          Where outbound calls carry the application's caller, the user of the
          From that it sends: in From (`from`), in a P-Asserted-Identity
          `sip:<caller>@<identityDomain>` while From has `fromUser` (`pai`), or in both.
          The application's own identity headers do not go to the provider.
        '';
      };
    };
  });

  client = types.submodule {
    options = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Serve this client group through the gateway.";
      };
      domain = mkOption {
        type = types.strMatching "([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?";
        example = "sip.example.com";
        description = "Domain that the clients call, as in `sip:1001@sip.example.com`.";
      };
      users = mkOption {
        type = types.listOf (types.strMatching "[A-Za-z0-9+*#._-]+");
        default = [];
        example = ["1001" "support"];
        description = ''
          Called users or numbers at `domain` whose calls go to this
          application; all when empty. Applications may share a domain, but
          not users.
        '';
      };
      transports = mkOption {
        type = types.nullOr (types.addCheck (types.nonEmptyListOf (types.enum ["udp" "tcp" "tls" "wss"])) lib.allUnique);
        default = null;
        example = ["tcp"];
        description = "Transports that the clients may use, `wss` for browsers over WebSocket; every transport that the gateway offers but `wss` when `null`.";
      };
      origins = mkOption {
        type = types.listOf (types.strMatching "https?://[^/ ]+");
        default = [];
        example = ["https://phone.example.com"];
        description = ''
          Origins of the web pages whose browsers may connect over WebSocket
          (`wss`), as the browsers send them. A gateway's groups over WebSocket
          share their origins: any, when one of them lists none.
        '';
      };
      sources = mkOption {
        type = sourceList;
        example = ["192.0.2.0/27" "2001:db8:5::/48"];
        description = ''
          One or more addresses or networks allowed to send SIP requests.
          The gateway checks the source even with valid credentials.
        '';
      };
      mediaEncryption = common.mediaEncryption "the client group";
      codecs = common.codecs "the client group";
      t38 = common.t38 "the client group's phones";
      dtmf = common.dtmf "the client group's phones";
      authentication = mkOption {
        type = types.nullOr (types.submodule {
          options = {
            realm = mkOption {
              type = types.nullOr types.nonEmptyStr;
              default = null;
              description = "Realm of the gateway's challenges; `domain` when `null`.";
            };
            users = mkOption {
              type = types.attrsOf (types.submodule {
                options = {
                  password = mkOption {
                    type = types.nullOr secretSource;
                    default = null;
                    description = "Secret source of the user's password. The gateway's machine reads it.";
                  };
                  ha1 = mkOption {
                    type = types.nullOr (types.either (types.strMatching "[0-9a-f]{32}") secretSource);
                    default = null;
                    example = "0123456789abcdef0123456789abcdef";
                    description = ''
                      The MD5 hash of `<user>:<realm>:<password>`, instead of
                      the password: a secret source, or text, which the Nix
                      store shows to everyone on the machine.
                    '';
                  };
                  numbers = mkOption {
                    type = types.listOf (types.strMatching "[A-Za-z0-9+*#._-]+");
                    default = [];
                    example = ["1001" "+4930123457"];
                    description = "Numbers at which the application calls the user once it has registered, as `sip:<number>@<domain>`, besides its name.";
                  };
                };
              });
              default = {};
              example = lib.literalExpression ''{ alice.password = { sopsFile = ./phones.enc.json; key = "alice"; }; }'';
              description = "Users that the clients authenticate as, by name, each with a `password` or an `ha1`.";
            };
            oidc = mkOption {
              type = types.nullOr (types.submodule {
                options = {
                  issuer = mkOption {
                    type = types.strMatching "https://[^ ;]+";
                    example = "https://login.example.com/realms/phones";
                    description = "The OpenID provider, as the `iss` of its tokens; the gateway reads its keys through its discovery document, over HTTPS.";
                  };
                  audience = mkOption {
                    type = types.strMatching "[^ ;,\"\\]+";
                    description = "The `aud` that tokens must have.";
                  };
                  userClaim = mkOption {
                    type = types.strMatching "[A-Za-z0-9_.-]+";
                    default = "sip_identity";
                    description = "The claim that holds the user name, as `alice` for `sip:alice@<domain>`.";
                  };
                };
              });
              default = null;
              description = ''
                Access tokens of an OpenID provider, which clients may present
                instead of a password, as `Authorization: Bearer` in
                registrations and `Proxy-Authorization: Bearer` in calls (RFC
                8898), over TLS or WSS. The gateway checks their signature, issuer,
                audience and expiry, which they must have.
              '';
            };
          };
        });
        default = null;
        description = ''
          Authentication of the clients' requests by the gateway, which then
          tells the application who calls in P-Asserted-Identity. When `null`,
          calls reach the application unauthenticated.
        '';
      };
      registration = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Whether authenticated users can register with the gateway, so that the
          application can call them at `sip:<user>@<domain>`. Needs
          `authentication`.
        '';
      };
      pings = common.pings "the client group's phones";
      maxCalls = common.maxCalls "the client group's phones together";
    };
  };
in {
  _class = "service";
  key = toString ./app.nix;
  imports = [top.self.modules.service.mesh];

  options.idr.sip = {
    port = mkOption {
      type = types.port;
      default = defaultSipPort app.transport;
      defaultText = lib.literalMD "5061 with TLS, else 5060";
      description = "Port that the application receives SIP on.";
    };
    transport = mkOption {
      type = types.enum ["udp" "tcp" "tls"];
      default = "udp";
      description = ''
        Transport between the gateways and the application, over the mesh. With
        `"tls"`, the gateways do not check the application's certificate: the
        mesh already authenticates both. On the mesh, the gateways present their
        first `idr.sip.gateway.tls.certificates`, or without any, a certificate of
        their own, made once on each machine.
      '';
    };
    addresses = mkOption {
      type = types.enum ["announced" "source"];
      default =
        if config.idr.mesh.ipv4Placeholder
        then "source"
        else "announced";
      defaultText = lib.literalMD "`\"source\"` with `idr.mesh.ipv4Placeholder`, else `\"announced\"`";
      description = ''
        Where the gateways send the application's media: with `"announced"`,
        to the addresses that it announces in SDP; with `"source"`, to the
        address that its messages come from. Use `"source"` for applications
        that announce addresses that the mesh does not reach, such as the
        IPv4 placeholder.
      '';
    };
    mediaEncryption = common.mediaEncryption "the application";
    codecs = common.codecs "the application";
    t38 = common.t38 "the application";
    pings = common.pings "the application";
    maxCalls = common.maxCalls "the application's instances together, through all its trunks and client groups,";
    recording = common.recording "the application";
    authentication = mkOption {
      type = types.nullOr (credentials "the application");
      default = null;
      description = ''
        Credentials that the gateways answer the application's challenges with.
        When `null`, the challenges go back to the caller, who answers with its
        own credentials.
      '';
    };
    mediaPorts = {
      from = mkOption {
        type = types.port;
        example = 10000;
        description = "First of the UDP ports that the application receives media on, which the gateways may send to.";
      };
      to = mkOption {
        type = types.port;
        example = 20000;
        description = "Last of the UDP ports that the application receives media on.";
      };
    };
    health = mkOption {
      type = types.nullOr (types.submodule {
        options = {
          port = mkOption {
            type = types.port;
            description = "HTTP port of the health check.";
          };
          path = mkOption {
            type = types.str;
            default = "/";
            description = "HTTP path of the health check, which answers 200 when the instance takes calls.";
          };
        };
      });
      default = null;
      example = {port = 8081;};
      description = ''
        A periodic HTTP check of each instance, for
        applications whose answers to SIP OPTIONS do not tell whether they take
        calls. When `null`, the gateways send SIP OPTIONS.
      '';
    };
  };

  options.idr.sip.gateways = mkOption {
    default = {};
    description = "SIP gateways that connect this application to trunks and clients, keyed by a name local to the application.";
    type = types.attrsOf (types.submodule ({config, ...}: let
      gateway = config;
    in {
      options =
        {
          id = mkOption {
            type = common.meshId;
            example = "bbbbbbbbbbbb";
            description = "Mesh ID of the gateway.";
          };
          psk = mkOption {
            type = secretSource;
            description = "Secret source of the PSK that this application and the gateway share. The gateway's machine reads it too.";
          };
          port = mkOption {
            type = types.port;
            default =
              if options.idr.sip.port.highestPrio < (lib.mkOptionDefault null).priority
              then app.port
              else defaultSipPort gateway.transport;
            defaultText = lib.literalMD "the application's explicit `idr.sip.port`, otherwise 5061 with TLS or 5060";
            description = "Port that this gateway uses to reach the application.";
          };
          trunks = mkOption {
            type = types.attrsOf trunk;
            default = {};
            apply = lib.filterAttrs (_: t: t.enable);
            description = "SIP trunks that the gateway connects the application to, by names of letters, digits, `-` and `_`.";
          };
          clients = mkOption {
            type = types.attrsOf client;
            default = {};
            apply = lib.filterAttrs (name: group:
              group.enable
              && lib.assertMsg (group.sources != [])
              "SIP client group '${name}' needs at least one source. Set enable = false to disable it.");
            description = "Groups of phones and softphones that call the application through the gateway, by names of letters, digits, `-` and `_`.";
          };
        }
        // lib.genAttrs overridable (name:
          mkOption {
            inherit (options.idr.sip.${name}) type;
            default = app.${name};
            defaultText = lib.literalMD "the application's `idr.sip.${name}`";
            description = "The application's `idr.sip.${name}` for this gateway.";
          })
        // {
          secrets = mkOption {
            type = types.attrsOf types.raw;
            readOnly = true;
            internal = true;
            description = "The secret sources that the gateway reads for the application.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = ''
              Module for the gateway to import: it makes the application a peer of
              the gateway and adds its trunks and clients to the gateway.
            '';
          };
        };

      # The secrets that the gateway reads for the application, by their names
      # there.
      config.secrets =
        lib.optionalAttrs (gateway.authentication != null) {"sip-${meshId}" = gateway.authentication.password;}
        // lib.concatMapAttrs (name: trunk:
          lib.optionalAttrs (trunk.authentication != null) {"sip-${meshId}-t-${name}" = trunk.authentication.password;}
          // lib.optionalAttrs (registrationCredentials trunk != null) {"sip-${meshId}-r-${name}" = (registrationCredentials trunk).password;})
        gateway.trunks
        // lib.concatMapAttrs (group: client:
          lib.concatMapAttrs (user: credentials: lib.optionalAttrs (clientSecret credentials != null) {${common.clientSecret meshId group user} = clientSecret credentials;})
          (clientUsers client))
        gateway.clients;

      config.module = {
        imports = [top.self.modules.service.sip-gateway];
        idr.mesh.peers.${meshId}.psk = gateway.psk;
        idr.sip.gateway.apps.${meshId} = {
          ipv6Prefix = meshPrefix;
          inherit (gateway) port transport addresses mediaEncryption codecs t38 health pings maxCalls recording secrets;
          authUser =
            if gateway.authentication == null
            then null
            else gateway.authentication.username;
          trunks = lib.mapAttrs (_: trunk:
            builtins.removeAttrs trunk ["enable" "authentication" "registration"]
            // {
              authUser =
                if trunk.authentication == null
                then null
                else trunk.authentication.username;
              realm =
                if trunk.authentication == null
                then null
                else trunk.authentication.realm;
              # The registration with its defaults applied.
              registration = let
                registration = trunk.registration;
                credentials = registrationCredentials trunk;
              in
                if registration == null || credentials == null
                then null
                else {
                  inherit (registration) expires;
                  user =
                    if registration.user != null
                    then registration.user
                    else credentials.username;
                  domain =
                    if registration.domain != null
                    then registration.domain
                    else trunk.host;
                  authUser = credentials.username;
                  inherit (credentials) realm;
                  # Which password, for gateways that compare trunks of one account.
                  password = builtins.hashString "sha256" (builtins.toJSON credentials.password);
                };
            })
          gateway.trunks;
          clients = lib.mapAttrs (_: client:
            builtins.removeAttrs client ["enable" "authentication" "registration"]
            // {
              authentication =
                if client.authentication == null
                then null
                else {
                  realm =
                    if client.authentication.realm != null
                    then client.authentication.realm
                    else client.domain;
                  users =
                    lib.mapAttrs (_: credentials: {
                      ha1 =
                        if builtins.isString credentials.ha1
                        then credentials.ha1
                        else null;
                      hashed = credentials.ha1 != null;
                      inherit (credentials) numbers;
                    })
                    client.authentication.users;
                  inherit (client.authentication) oidc;
                };
              registration = client.authentication != null && client.registration;
            })
          gateway.clients;
        };
      };
    }));
  };

  config = {
    assertions = [
      {
        assertion = lib.all (gateway: lib.all lib.id (lib.mapAttrsToList (name: _: builtins.match "[A-Za-z0-9_-]{1,40}" name != null) (gateway.trunks // gateway.clients))) (lib.attrValues config.idr.sip.gateways);
        message = "Names of idr.sip.gateways.<name>.trunks and clients may only contain letters, digits, - and _, at most 40.";
      }
      {
        assertion = lib.all (gateway: lib.all (trunk: trunk.sources != []) (lib.attrValues gateway.trunks)) (lib.attrValues config.idr.sip.gateways);
        message = ''A SIP trunk needs sources = "auto" or a nonempty source list. Set enable = false to disable the trunk.'';
      }
      {
        assertion = lib.all (gateway: lib.all (trunk: builtins.match "[0-9.]+|.*:.*" trunk.host == null || trunk.domain != trunk.host) (lib.attrValues gateway.trunks)) (lib.attrValues config.idr.sip.gateways);
        message = "idr.sip.gateways.<name>.trunks.<name>.domain is required when host is an IP address.";
      }
      {
        assertion = lib.all (gateway: lib.all (trunk: (trunk.fromUser != null) == (trunk.callerId == "pai")) (lib.attrValues gateway.trunks)) (lib.attrValues config.idr.sip.gateways);
        message = "A SIP trunk's callerId is \"pai\" exactly when it has fromUser, which takes the caller's place in From.";
      }
      {
        assertion = lib.all (gateway: lib.all (trunk: trunk.registration == null || registrationCredentials trunk != null) (lib.attrValues gateway.trunks)) (lib.attrValues config.idr.sip.gateways);
        message = "A SIP trunk's registration needs credentials: its own authentication, or the trunk's.";
      }
      {
        assertion = lib.all (gateway:
          lib.all (client:
            lib.all (user: lib.length (lib.filter (value: value != null) [user.password user.ha1]) == 1) (lib.attrValues (clientUsers client)))
          (lib.attrValues gateway.clients)) (lib.attrValues config.idr.sip.gateways);
        message = "Each user of a SIP client group's authentication needs exactly one of password and ha1.";
      }
      {
        assertion = lib.all (gateway: lib.all (client: lib.all (user: builtins.match "[A-Za-z0-9._+-]{1,64}" user != null) (lib.attrNames (clientUsers client))) (lib.attrValues gateway.clients)) (lib.attrValues config.idr.sip.gateways);
        message = "Names of SIP client users may only contain letters, digits, ., _, + and -, at most 64.";
      }
    ];

    # The gateways read these files, which only this service's project can give
    # them access to.
    idr.secrets-recipients = lib.concatMap (gateway: top.idr-lib.secretSopsFiles (lib.attrValues gateway.secrets)) (lib.attrValues config.idr.sip.gateways);

    # Probe the application's own mesh address, just as its gateways do. An
    # gateway-specific override describes that gateway's view of the application.
    idr.mesh.healthChecks.sip = lib.mkIf (app.health != null && config.idr.mesh.rolling.enable) (lib.mkDefault {
      http = {
        host = "mesh";
        inherit (app.health) port path;
      };
    });

    # The application reaches its trunks' and clients' domains through the
    # gateways, which reach its SIP port, its health check and its media ports.
    idr.mesh.peers = lib.mkMerge (lib.mapAttrsToList (_: gateway: {
        ${gateway.id} = {
          inherit (gateway) psk;
          inbound = {
            signalling = {
              proto =
                if gateway.transport == "udp"
                then "udp"
                else "tcp";
              inherit (gateway) port;
            };
            media = {
              proto = "udp";
              port = app.mediaPorts;
            };
            health = lib.mkIf (gateway.health != null) {
              proto = "tcp";
              inherit (gateway.health) port;
            };
          };
          names =
            lib.unique (lib.mapAttrsToList (_: trunk: trunk.domain) (lib.filterAttrs (_: trunk: trunk.direction != "inbound") gateway.trunks)
              ++ lib.mapAttrsToList (_: client: client.domain) gateway.clients);
        };
      })
      config.idr.sip.gateways);
  };
}
