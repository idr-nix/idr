# Authelia in its own configuration format, with secrets
# that reach it as systemd credentials, never through the store.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isSecret;
  cfg = config.idr.authelia;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  authelia = lib.getExe cfg.package;
  # A restricted bind can succeed. Check it even in a fixed-password
  # deployment, since LDAP may gain initial passwords before this portal
  # receives the same deployment. The LDAP URL has several valid spellings.
  directories = lib.attrValues (config.idr.ldap-client or {});
  idrLDAP = directories != [] && defined ["authentication_backend" "ldap"];
  userPasswords = idrLDAP && lib.any (client: client.passwordChanges) directories;
  patched = pkgs.callPackage ./package.nix {};

  # idr's systemd module names the unit; without it, the directory of the
  # configuration data has its name.
  unit = config.systemd.unitName or (baseNameOf (dirOf config.configData."authelia.yml".path));
  # The dynamic user and state directory, of at most 31 characters, as user
  # names are.
  instance =
    if builtins.match "[A-Za-z0-9_-]{1,22}" unit != null
    then "authelia-${unit}"
    else "authelia-${builtins.substring 0 16 (builtins.hashString "sha256" unit)}";
  state = "/var/lib/${instance}";
  credentials = "/run/credentials/${unit}.service";

  # The users file: given whole, or written on the machine from the users,
  # with each password hash in place of its placeholder.
  usersSecret =
    if cfg.usersFile != null
    then cfg.usersFile
    else if cfg.users != {}
    then config.idr.secrets.authelia-users
    else null;
  hashes = lib.imap0 (index: name: {
    inherit name;
    variable = "PASSWORD_${toString index}";
  }) (lib.attrNames cfg.users);
  usersSkeleton = pkgs.writeText "${instance}-users.json" (builtins.toJSON {
    users = lib.listToAttrs (map (hash:
      lib.nameValuePair hash.name (cfg.users.${hash.name} // {password = "@IDR_${hash.variable}@";}))
    hashes);
  });

  # Settings that Authelia takes from a file named by an environment
  # variable, `AUTHELIA_<KEY>_FILE`: those of Authelia 4.39 whose key ends in
  # key, secret, password, token or certificate_chain, outside lists.
  fileKeys = [
    "authentication_backend.ldap.password"
    "authentication_backend.ldap.tls.certificate_chain"
    "authentication_backend.ldap.tls.private_key"
    "duo_api.integration_key"
    "duo_api.secret_key"
    "identity_providers.oidc.hmac_secret"
    "identity_providers.oidc.issuer_certificate_chain"
    "identity_providers.oidc.issuer_private_key"
    "identity_validation.reset_password.jwt_secret"
    "notifier.smtp.password"
    "notifier.smtp.tls.certificate_chain"
    "notifier.smtp.tls.private_key"
    "session.redis.high_availability.sentinel_password"
    "session.redis.password"
    "session.redis.tls.certificate_chain"
    "session.redis.tls.private_key"
    "session.secret"
    "storage.encryption_key"
    "storage.mysql.password"
    "storage.mysql.tls.certificate_chain"
    "storage.mysql.tls.private_key"
    "storage.postgres.password"
    "storage.postgres.ssl.key"
    "storage.postgres.tls.certificate_chain"
    "storage.postgres.tls.private_key"
  ];
  credentialOf = key: "authelia-${lib.replaceStrings ["." "_"] ["-" "-"] key}";
  variableOf = key: "AUTHELIA_${lib.toUpper (lib.replaceStrings ["."] ["_"] key)}_FILE";

  # Use Authelia's own identities where they are mandatory and unique; OIDC
  # keys have none, as a key_id is optional and unique only per use. Other
  # list entries can opt into merging with an IDR-only _id. Position is
  # independent of ID.
  belowSettings = loc:
    if loc == []
    then []
    else if lib.take 3 loc == ["idr" "authelia" "settings"]
    then lib.drop 3 loc
    else belowSettings (lib.tail loc);
  inherit
    (top.idr-lib.types.jsonMergedBy {
      description = "list of Authelia configuration values, merged by ID";
      atomTypes = [top.idr-lib.types.settingsSecret];
      key = loc: let
        path = belowSettings loc;
      in
        if path == ["identity_providers" "oidc" "clients"]
        then "client_id"
        else if path == ["session" "cookies"]
        then "domain"
        else "_id";
    })
    json
    ;

  isObject = value: lib.isAttrs value && !(value ? outPath) && !(isSecret value);
  at = path: value:
    if path == []
    then value
    else if isObject value && value ? ${lib.head path}
    then at (lib.tail path) value.${lib.head path}
    else null;
  defined = path: at path cfg.settings != null;

  # Scalar secret references use Authelia's _FILE variables, as sources do.
  scalarReferences = lib.filterAttrs (_: isSecret) (lib.genAttrs fileKeys (key: at (lib.splitString "." key) cfg.settings));
  plaintextScalars = lib.filter (key: defined (lib.splitString "." key) && !(scalarReferences ? ${key})) fileKeys;
  duplicateSecrets = lib.attrNames (lib.intersectAttrs scalarReferences cfg.secrets);
  scalarSecretMessage = "idr.authelia.settings of service ${unit}: give ${lib.concatStringsSep ", " plaintextScalars} as runtime secret references or in idr.authelia.secrets.";
  duplicateSecretMessage = "idr.authelia of service ${unit}: ${lib.concatStringsSep ", " duplicateSecrets} are defined in both settings and secrets.";

  # The remaining references are rendered with Authelia's template filter.
  found = value:
    if isSecret value
    then [value]
    else if isObject value
    then lib.concatMap found (lib.attrValues value)
    else if lib.isList value
    then lib.concatMap found value
    else [];
  references = found settings;
  hashed = text: builtins.substring 0 16 (builtins.hashString "sha256" text);
  referenceCredential = secret: "authelia-ref-${hashed (toString secret.path)}";
  # Within a list, Authelia reads secrets through its template filter, which
  # puts a file's content, without trailing newlines, in a double-quoted YAML
  # string.
  marker = secret: "@@idr-authelia-secret-${hashed (toString secret.path)}@@";
  templated = references != [];

  # Defaults that depend on what the settings give, and what idr owns.
  provided = {
    server.address = "tcp://[::]:${toString cfg.port}${basePath}";
  };
  defaults =
    lib.optionalAttrs (!(lib.any (backend: defined ["storage" backend]) ["local" "mysql" "postgres"])) {
      storage.local.path = "${state}/db.sqlite3";
    }
    // lib.optionalAttrs (!(lib.any (notifier: defined ["notifier" notifier]) ["filesystem" "smtp"])) {
      notifier.filesystem.filename = "${state}/notification.txt";
    }
    // lib.optionalAttrs (usersSecret != null) {
      authentication_backend = {
        file.path = "${credentials}/authelia-users";
        # Authelia cannot write the file, which the deployment gives.
        password_reset.disable = true;
        password_change.disable = true;
      };
    };
  clean = value:
    if isObject value
    then lib.mapAttrs (_: clean) (lib.filterAttrs (_: inner: inner != null) value)
    else if lib.isList value
    then
      map (item:
        clean (
          if isObject item
          then builtins.removeAttrs item ["_id"]
          else item
        ))
      value
    else value;
  settings = clean (lib.updateManyAttrsByPath (lib.mapAttrsToList (key: _: {
      path = lib.splitString "." key;
      update = _: null;
    })
    scalarReferences)
  cfg.settings);
  effective = lib.recursiveUpdate (lib.recursiveUpdate defaults settings) provided;
  marked = value:
    if isSecret value
    then marker value
    else if isObject value
    then lib.mapAttrs (_: marked) value
    else if lib.isList value
    then map marked value
    else value;
  # JSON is YAML. With the template filter, Authelia treats `{{` as the start
  # of an action, so the configuration's own `{{` become actions that print it.
  text = let
    plain = builtins.toJSON (marked effective);
    secrets = lib.unique references;
  in
    if templated
    then
      lib.replaceStrings
      (map (secret: "\"${marker secret}\"") secrets)
      (map (secret: "{{ secret \"${credentials}/${referenceCredential secret}\" | quote }}") secrets)
      (lib.replaceStrings ["{{"] ["{{\"{{\"}}"] plain)
    else plain;
  file = assert lib.assertMsg (deprecatedSecrets == []) deprecatedSecretMessage;
  assert lib.assertMsg (plaintextScalars == []) scalarSecretMessage;
  assert lib.assertMsg (duplicateSecrets == []) duplicateSecretMessage;
    pkgs.writeText "authelia-${instance}.yml" text;

  start = pkgs.writers.writeNu "authelia-start" ''
    def main [binary: string, configuration: string] {
      let result = (^$binary config validate --config $configuration | complete)
      let report = $"($env.RUNTIME_DIRECTORY)/validation.log"
      if $result.exit_code != 0 {
        # The validator's report can show secret values, so it stays out of
        # the journal, in the service's private runtime directory.
        [$result.stdout $result.stderr] | str join (char newline) | save --force $report
        print --stderr $"Authelia configuration validation failed. Read ($report) as root."
        exit $result.exit_code
      }
      rm --force $report
      exec $binary --config $configuration
    }
  '';

  # The secrets that Authelia reads, as systemd credentials.
  scalarSecrets = cfg.secrets // scalarReferences;
  loaded =
    lib.mapAttrs' (key: secret: lib.nameValuePair (credentialOf key) secret) scalarSecrets
    // lib.optionalAttrs (usersSecret != null) {authelia-users = usersSecret;}
    // lib.listToAttrs (map (secret: lib.nameValuePair (referenceCredential secret) secret) references);
  restarts = lib.unique (map (secret: secret.restartTarget) (lib.attrValues loaded));

  # Session cookies and where the portal is.
  cookies = let
    value = at ["session" "cookies"] cfg.settings;
  in
    if lib.isList value
    then value
    else [];
  portalOf = cookie: let
    url = cookie.authelia_url or null;
    parsed =
      if lib.isString url
      then builtins.match "https://([a-z0-9.-]+)(:([0-9]{1,5}))?(/([A-Za-z0-9]+/?)?)?" url
      else null;
    port = lib.elemAt parsed 2;
    segment = lib.elemAt parsed 4;
  in
    if parsed == null || (port != null && (lib.toIntBase10 port < 1 || lib.toIntBase10 port > 65535))
    then null
    else rec {
      host = lib.head parsed;
      authority = host + lib.optionalString (port != null) ":${port}";
      path =
        if segment == null
        then "/"
        else "/${lib.removeSuffix "/" segment}";
      domains = [authority] ++ lib.optional (port != null && lib.toIntBase10 port == 443) host;
    };
  cookieProblems = lib.concatMap (cookie: let
    domain = cookie.domain or null;
    portal = portalOf cookie;
    name = "session.cookies entry for ${toString domain}";
  in
    lib.optional (!(lib.isString domain) || builtins.match "[a-z0-9-]+(\\.[a-z0-9-]+)+" domain == null) "${name}: domain must be a lowercase DNS name with at least one dot"
    ++ lib.optional (lib.isString domain && (lib.hasSuffix ".mesh" domain || domain == "mesh")) "${name}: domain must be the name browsers use, not a mesh name"
    ++ lib.optional (portal == null) "${name}: authelia_url must be an HTTPS URL with a DNS host, an optional port, and at most one alphanumeric path segment"
    ++ lib.optional (portal != null && lib.isString domain && portal.host != domain && !(lib.hasSuffix ".${domain}" portal.host)) "${name}: the host of authelia_url must be the domain or below it")
  cookies;
  portals = lib.filter (portal: portal != null) (map portalOf cookies);
  portalDomains = lib.unique (lib.concatMap (portal: portal.domains) portals);
  portalPaths = lib.unique (map (portal: portal.path) portals);
  subpaths = lib.remove "/" portalPaths;
  basePath =
    if subpaths == []
    then "/"
    else lib.head subpaths;

  # Secrets that only references may give: OIDC keys and plaintext client
  # secrets, which would otherwise be in the store.
  inList = value: path: let
    items = at path cfg.settings;
  in
    if lib.isList items
    then map (item: item.${value} or null) items
    else [];
  jwksPath = ["identity_providers" "oidc" "jwks"];
  storedKeys = lib.filter (key: !(isSecret key)) (inList "key" jwksPath);
  # Authelia requires a key_id to be unique among the keys of one use, and
  # counts every use but enc as signing.
  keyIds = lib.filter lib.isString (lib.zipListsWith (id: use:
    if lib.isString id && id != ""
    then id + lib.optionalString (use == "enc") " (enc)"
    else null) (inList "key_id" jwksPath) (inList "use" jwksPath));
  sharedKeyIds = lib.unique (lib.filter (id: lib.count (other: other == id) keyIds > 1) keyIds);
  clientsPath = ["identity_providers" "oidc" "clients"];
  plainClientSecrets = lib.filter (secret: secret != null && secret != "" && !(isSecret secret) && !(lib.isString secret && lib.hasPrefix "$" secret && !(lib.hasPrefix "$plaintext$" secret))) (inList "client_secret" clientsPath);
  # Authelia also translates these deprecated settings after reading the file.
  deprecatedSecrets =
    lib.optional (defined ["jwt_secret"]) "jwt_secret (use idr.authelia.secrets.\"identity_validation.reset_password.jwt_secret\")"
    ++ lib.optional (lib.any (secret: secret != null) (inList "secret" clientsPath)) "identity_providers.oidc.clients[].secret (use client_secret)";
  deprecatedSecretMessage = "idr.authelia.settings of service ${unit}: deprecated secret settings: ${lib.concatStringsSep ", " deprecatedSecrets}.";
  # Authelia maps these aliases after IDR has evaluated the settings.
  traces = lib.any (path: at path cfg.settings == "trace") [["log" "level"] ["log_level"] ["logs_level"]];
  serverTLS = lib.any defined [["server" "tls"] ["tls_key"] ["tls_cert"]];
  # Where a client in the workload's namespace reaches the metrics, when
  # Authelia serves them over TCP: the address that it listens on, or
  # loopback for a wildcard, with Authelia's defaults for what the address
  # leaves out. A host name other than localhost is resolved only on the
  # machine.
  metricsEndpoint = let
    given = at ["telemetry" "metrics" "address"] cfg.settings;
    text =
      if given == null
      then "tcp://:9959/metrics"
      else given;
    parts = builtins.match "(([a-z0-9]+)://)?(\\[[^]]*]|[^[/:]*)(:([0-9]{0,5}))?(/.*)?" text;
    scheme =
      if lib.elemAt parts 1 != null
      then lib.elemAt parts 1
      else if lib.hasPrefix "/" text
      then "unix"
      else "tcp";
    host = lib.removePrefix "[" (lib.removeSuffix "]" (lib.elemAt parts 2));
    portText = lib.elemAt parts 4;
    port =
      if portText == null || portText == "" || lib.toIntBase10 portText == 0
      then 9959
      else lib.toIntBase10 portText;
    address =
      if lib.elem host ["" "localhost"]
      then
        if scheme == "tcp6"
        then "::1"
        else "127.0.0.1"
      else top.idr-lib.listenerAddress host;
  in
    if at ["telemetry" "metrics" "enabled"] cfg.settings == true && lib.isString text && parts != null && lib.elem scheme ["tcp" "tcp4" "tcp6"] && address != null && port <= 65535
    then {
      inherit address port;
      path =
        if lib.elemAt parts 5 == null
        then "/metrics"
        else lib.elemAt parts 5;
    }
    else null;

  ingressIds = map (gateway: gateway.id) (lib.filter (gateway: gateway.ingress != null) (lib.attrValues config.idr.envoy.gateways));
  meshId = config.idr.mesh.id;
  cluster = "${meshId}-authelia";
  sharedPortalHost = cfg.portalVirtualHost != null;
  # Only the ingress sets Authelia's forwarding metadata.
  portalHeaders = {
    request_headers_to_add = [
      {
        header = {
          key = "x-forwarded-for";
          value = "%DOWNSTREAM_DIRECT_REMOTE_ADDRESS_WITHOUT_PORT%";
        };
        append_action = "OVERWRITE_IF_EXISTS_OR_ADD";
      }
    ];
    request_headers_to_remove = ["x-forwarded-host" "x-forwarded-uri" "x-forwarded-method" "x-original-url" "x-original-method"];
  };
  portalEnvoy = routes: {
    resources = {
      routes = [
        {
          name = routes;
          virtual_hosts = [
            ({
                name =
                  if sharedPortalHost
                  then cfg.portalVirtualHost
                  else cluster;
                # In a shared vhost this route must precede an app's catchall.
                # Its exemption and headers apply only to the portal.
                routes = lib.mkBefore (map (path:
                  {
                    match =
                      if path == "/"
                      then {prefix = "/";}
                      else {path_separated_prefix = path;};
                    typed_per_filter_config."envoy.filters.http.ext_authz" = {
                      "@type" = "type.googleapis.com/envoy.extensions.filters.http.ext_authz.v3.ExtAuthzPerRoute";
                      disabled = true;
                    };
                    route = {
                      inherit cluster;
                      # Another instance, when one has gone and the
                      # ingress does not know it yet.
                      retry_policy = {
                        retry_on = "connect-failure";
                        num_retries = 2;
                      };
                    };
                  }
                  // lib.optionalAttrs sharedPortalHost portalHeaders)
                portalPaths);
              }
              // lib.optionalAttrs (!sharedPortalHost) ({domains = portalDomains;} // portalHeaders))
          ];
        }
      ];
      clusters = [
        {
          name = cluster;
          type = "STRICT_DNS";
          dns_lookup_family = "V6_ONLY";
          per_connection_buffer_limit_bytes = 32768;
          # A gone instance fails fast, so that a retry reaches another.
          connect_timeout = "1s";
          # Instances that do not answer get no requests while others do.
          health_checks = [
            {
              timeout = "2s";
              interval = "5s";
              unhealthy_threshold = 2;
              healthy_threshold = 1;
              http_health_check.path = "/api/health";
            }
          ];
          load_assignment = {
            cluster_name = cluster;
            endpoints = [
              {
                lb_endpoints = [
                  {
                    endpoint.address.socket_address = {
                      address = "${meshId}.mesh";
                      port_value = cfg.port;
                    };
                  }
                ];
              }
            ];
          };
        }
      ];
    };
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "Authelia on ${unit} must re-encrypt its database before replacing storage.encryption_key." [
      (scalarSecrets."storage.encryption_key" or null)
    ])
    (top.idr-lib.blockSecretRotation "Authelia on ${unit} must keep sessions, tokens and OIDC logins valid during a key change."
      (lib.filter isSecret ([
          (scalarSecrets."session.secret" or null)
          (scalarSecrets."identity_providers.oidc.hmac_secret" or null)
          (scalarSecrets."identity_validation.reset_password.jwt_secret" or null)
        ]
        ++ inList "key" jwksPath ++ inList "client_secret" clientsPath)))
    top.self.modules.service.preset
    top.self.modules.service.envoy-gateways
    top.self.modules.service.telemetry
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${instance}";};})
  ];

  # Each selected ingress gets the portal in its own route table.
  options.idr.envoy.gateways = mkOption {
    type = types.attrsOf (types.submodule {
      options.ingress = mkOption {
        type = types.nullOr (types.submodule ({config, ...}: {
          config.envoy = portalEnvoy config.routes;
        }));
      };
    });
  };

  options.idr.authelia = {
    package = mkOption {
      type = types.package;
      default =
        if idrLDAP
        then patched
        else pkgs.authelia;
      defaultText = lib.literalMD "IDR Authelia for an IDR LDAP client, otherwise `pkgs.authelia`";
      description = "Authelia package to run.";
    };
    port = mkOption {
      type = types.port;
      default = 9091;
      description = "TCP port that Authelia listens on in its private network namespace. Mesh peers reach it at `<mesh id>.mesh` when their entry lists the port in `inbound`.";
    };
    settings = mkOption {
      type = types.submodule {freeformType = types.attrsOf json;};
      default = {};
      description = ''
        Authelia's configuration, in its own format. A secret reference, as
        `config.idr.secrets.<name>` gives, can take the place of any string, such as
        a key in `identity_providers.oidc.jwks` or a client's `client_secret`:
        Authelia reads it on the machine. Scalar settings that Authelia can
        read from a file also accept a source in `secrets`.
        Clients merge by `client_id` and cookies by `domain`, entries of
        other lists by an `_id` that they share. IDR removes `_id` from the
        generated list entries. Entries keep the order of their first
        occurrence, including the ordering of definitions by `lib.mkBefore`
        and `lib.mkAfter`. A null setting is omitted before applying defaults.
      '';
    };
    secrets = mkOption {
      type = types.attrsOf top.idr-lib.types.secret;
      default = {};
      example = lib.literalExpression ''
        {
          "storage.encryption_key" = {sopsFile = ./authelia.enc.json; key = "storage"; generate.password.length = 64; rotate = null;};
          "authentication_backend.ldap.password" = config.idr.secrets.ldap-bind;
        }
      '';
      description = ''
        Secrets by the setting of Authelia that they give, each a secret
        reference or source. Authelia reads each from its own file, as
        `AUTHELIA_<KEY>_FILE` names it, without trailing newlines. A change
        restarts Authelia. Supply `storage.encryption_key` here or as a
        runtime secret reference in `settings`.
      '';
    };
    portalVirtualHost = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "apps";
      description = ''
        Name of an existing Envoy virtual host in each gateway's `ingress.routes` table
        to which Authelia adds its portal subpath. The host's declaration
        supplies the matching authorities. By default Authelia declares
        a dedicated virtual host.
      '';
    };
    users = mkOption {
      type = types.attrsOf (types.submodule {
        freeformType = (pkgs.formats.json {}).type;
        options.password = mkOption {
          type = top.idr-lib.types.secret;
          description = "The user's password hash, as `authelia crypto hash generate` prints it.";
        };
      });
      default = {};
      example = lib.literalExpression ''
        {
          alice = {
            displayname = "Alice";
            email = "alice@example.com";
            groups = ["admins"];
            password = {sopsFile = ./authelia.enc.json; key = "alice";};
          };
        }
      '';
      description = ''
        Users by name, in the format of Authelia's users file, with each
        password hash as a secret. The machine writes the file, which Authelia
        reads as `usersFile`.
      '';
    };
    usersFile = mkOption {
      type = types.nullOr top.idr-lib.types.secret;
      default = null;
      description = ''
        Authelia's file of users and password hashes, in its YAML format, as a
        secret reference or source, in place of `users`. Authelia reads it as
        `authentication_backend.file.path` and cannot change it, so users can
        neither reset nor change their passwords. A change restarts Authelia.
      '';
    };
  };

  config = {
    assertions =
      lib.optional idrLDAP {
        assertion = cfg.package.outPath == patched.outPath;
        message = "Authelia service ${unit} needs the IDR package to enforce restricted LDAP binds.";
      }
      ++ lib.optional userPasswords {
        assertion = at ["authentication_backend" "password_change" "disable"] cfg.settings != true && at ["authentication_backend" "password_reset" "disable"] cfg.settings == true && at ["webauthn" "enable_passkey_login"] cfg.settings != true;
        message = "IDR LDAP with user-managed passwords requires password changes enabled, password reset disabled and passkey login disabled.";
      }
      ++ [
        {
          assertion = config.idr.mesh.enable || !lib.elem (config.idr.network.namespace or "root") ["root" "physical"];
          message = "Authelia service ${unit} needs a private network namespace. Set idr.mesh.id on a mesh machine or idr.network.join outside the mesh.";
        }
        {
          assertion = scalarSecrets ? "storage.encryption_key";
          message = "idr.authelia.storage.encryption_key of service ${unit} is required: Authelia encrypts its database with it. Supply it in secrets or as a runtime secret reference in settings.";
        }
        {
          assertion = lib.all (key: lib.elem key fileKeys) (lib.attrNames cfg.secrets);
          message = "idr.authelia.secrets of service ${unit} takes only the settings that Authelia reads from a file: ${lib.concatStringsSep ", " fileKeys}. Put other secrets in idr.authelia.settings as references.";
        }
        {
          assertion = plaintextScalars == [];
          message = scalarSecretMessage;
        }
        {
          assertion = duplicateSecrets == [];
          message = duplicateSecretMessage;
        }
        {
          assertion = !(defined ["server" "address"]);
          message = "idr.authelia.settings.server.address of service ${unit}: idr sets it from idr.authelia.port.";
        }
        {
          assertion = !serverTLS;
          message = "idr.authelia.settings of service ${unit} sets server TLS. Terminate browser TLS at the ingress. Between machines the mesh encrypts connections to Authelia.";
        }
        {
          assertion = !traces;
          message = "idr.authelia.settings of service ${unit}: the trace log level can expose sensitive values.";
        }
        {
          assertion = cfg.users == {} || cfg.usersFile == null;
          message = "idr.authelia of service ${unit} takes users or usersFile, not both.";
        }
        {
          assertion = usersSecret == null || !(defined ["authentication_backend" "file" "path"] || defined ["authentication_backend" "ldap"]);
          message = "idr.authelia.users or usersFile of service ${unit} sets authentication_backend.file.path; leave it and authentication_backend.ldap out of the settings.";
        }
        {
          assertion = usersSecret == null || lib.all (path: at path cfg.settings != false) [["authentication_backend" "password_reset" "disable"] ["authentication_backend" "password_change" "disable"]];
          message = "idr.authelia.users or usersFile of service ${unit} is read-only, so authentication_backend.password_reset and password_change must stay disabled. For an external reset, set only password_reset.custom_url.";
        }
        {
          assertion = cookieProblems == [];
          message = "idr.authelia.settings of service ${unit}:\n${lib.concatStringsSep "\n" cookieProblems}";
        }
        {
          assertion = lib.length subpaths <= 1;
          message = "idr.authelia.settings.session.cookies of service ${unit}: Authelia supports one non-root portal path per instance.";
        }
        {
          assertion = storedKeys == [];
          message = "idr.authelia.settings.identity_providers.oidc.jwks of service ${unit}: give each key as a secret reference, not as text or a file in the store. Entries that give parts of one key merge by a shared `_id`, not by `key_id`.";
        }
        {
          assertion = sharedKeyIds == [];
          message = "idr.authelia.settings.identity_providers.oidc.jwks of service ${unit}: keys of one use share a key_id: ${lib.concatStringsSep ", " sharedKeyIds}. Give each key its own key_id, or give entries that are parts of one key a shared `_id`.";
        }
        {
          assertion = plainClientSecrets == [];
          message = "idr.authelia.settings.identity_providers.oidc.clients of service ${unit}: a client_secret in the settings must be a digest, as `authelia crypto hash generate` prints, or a secret reference.";
        }
        {
          assertion = deprecatedSecrets == [];
          message = deprecatedSecretMessage;
        }
        {
          # Each marker stands for one reference.
          assertion = lib.length (lib.splitString "@@idr-authelia-secret-" (builtins.toJSON (marked settings))) == lib.length references + 1;
          message = "idr.authelia.settings of service ${unit} contains text that idr uses to place secrets: @@idr-authelia-secret-.";
        }
      ]
      ++ lib.optionals (ingressIds != []) [
        {
          assertion = portalDomains != [];
          message = "The ingress of service ${unit} serves Authelia's portal at session.cookies' authelia_url, which the settings lack.";
        }
        {
          assertion = !sharedPortalHost || (subpaths != [] && !(lib.elem "/" portalPaths));
          message = "idr.authelia.portalVirtualHost of service ${unit} requires a portal subpath for each cookie.";
        }
      ];

    idr.secrets-used = lib.attrValues loaded ++ map (user: user.password) (lib.attrValues cfg.users);
    idr.secrets = lib.mkIf (cfg.users != {} && cfg.usersFile == null) {
      authelia-users = {
        secrets = lib.listToAttrs (map (hash: lib.nameValuePair hash.variable cfg.users.${hash.name}.password) hashes);
        # JSON is YAML. Trailing newlines of a hash are dropped, as of
        # Authelia's other secrets.
        exec = pkgs.writers.writeNu "${instance}-users" ''
          mut text = open --raw ${usersSkeleton}
          for variable in ${builtins.toJSON (map (hash: hash.variable) hashes)} {
            let hash = $env | get $variable | str trim --right --char "\n" | to json
            $text = $text | str replace $'"@IDR_($variable)@"' $hash
          }
          $text
        '';
      };
    };
    # Authelia reads its credentials when it starts, so a changed secret
    # restarts it.
    idr.secrets-restarts = restarts;

    configData."authelia.yml".source = file;

    idr.telemetry.metrics = lib.mkIf (metricsEndpoint != null) {
      authelia = {
        format = "prometheus";
        tcp = metricsEndpoint;
      };
    };

    # systemd gives ExecStartPre and ExecStart separate credential snapshots.
    # Validate privately and then replace the launcher in the same process,
    # so Authelia starts with the snapshot that was just validated.
    process.argv = [start authelia file];

    systemd.service = {
      description = "Authelia authentication portal ${unit}";
      environment =
        lib.mapAttrs' (key: _: lib.nameValuePair (variableOf key) "${credentials}/${credentialOf key}") scalarSecrets
        // lib.optionalAttrs templated {X_AUTHELIA_CONFIG_FILTERS = "template";};
      serviceConfig = {
        # Started once its credentials are in place.
        Type = "exec";
        User = instance;
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        # Holds the validator's report over the restarts of a unit that fails.
        RuntimeDirectory = instance;
        RuntimeDirectoryMode = "0700";
        RuntimeDirectoryPreserve = "restart";
        LoadCredential = lib.mapAttrsToList (name: secret: "${name}:${toString secret.path}") loaded;
        # Started once Authelia answers; failed once it has gone.
        ExecStartPost = top.idr-lib.waitForHttp pkgs "Authelia" "http://127.0.0.1:${toString cfg.port}/api/health";
        Restart = "always";
        RestartSec = "5s";
        # Authelia ends its requests on SIGTERM.
        TimeoutStopSec = "30s";
      };
    };

    # The ingress reaches the portal, which it serves at the hosts of the
    # cookies' authelia_url.
    idr.mesh.peers = lib.mkIf config.idr.mesh.enable (lib.genAttrs ingressIds (_: {
      inbound.http = {
        proto = "tcp";
        inherit (cfg) port;
      };
    }));
  };
}
