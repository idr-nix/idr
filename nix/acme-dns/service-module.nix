top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkIf mkOption types;
  inherit (top.idr-lib) isSecret;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.acme-dns;
  inherit (cfg.settings) general api database;
  inherit (config.idr) mesh;
  unit = config.systemd.unitName;
  instance = "acme-dns-${top.idr-lib.shortHash 16 unit}";
  state = "/var/lib/${instance}";
  runtime = "/run/${instance}";
  port = types.ints.between 1 65535;
  name = types.addCheck (types.strMatching "([A-Za-z0-9_]([A-Za-z0-9_-]{0,61}[A-Za-z0-9_])?[.])*[A-Za-z0-9_]([A-Za-z0-9_-]{0,61}[A-Za-z0-9_])?") (value: lib.stringLength value <= 253);
  listen = builtins.match "([^:]*|[[][^]]+[]]):([0-9]{1,5})" general.listen;
  dnsPort =
    if listen == null
    then 0
    else lib.toIntBase10 (lib.last listen);
  dnsHost =
    if listen == null
    then ""
    else lib.head listen;
  probe = host: ipv4:
    if host == "0.0.0.0" || (host == "" && ipv4)
    then "127.0.0.1"
    else if lib.elem host ["" "[::]"]
    then "::1"
    else lib.removePrefix "[" (lib.removeSuffix "]" host);
  tcpOnly = lib.hasPrefix "tcp" general.protocol;
  tls = api.tls == "cert";
  postgres = database.engine == "postgres";
  password = lib.optional (cfg.databasePassword != null) cfg.databasePassword;
  files = lib.filterAttrs (_: isSecret) (lib.intersectAttrs {
      tls_cert_privkey = null;
      tls_cert_fullchain = null;
    }
    api);
  rendered = top.idr-lib.secretSettings {
    inherit pkgs;
    name = instance;
    settings =
      cfg.settings
      // {
        api = api // lib.mapAttrs (key: _: "/run/credentials/${unit}.service/${key}") files // {port = toString api.port;};
      };
  };
  secrets = rendered.secrets ++ lib.attrValues files ++ password;
  start = pkgs.writers.writeNu "acme-dns-start" (builtins.readFile ./start.nu);
  native =
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    }).json;
  apiHost = probe api.ip false;
  apiPublished =
    lib.any (top.idr-lib.portsOverlap {
      proto = "tcp";
      inherit (api) port;
    })
    config.idr.network.published;
  own = ''source=${builtins.toJSON unit},job="journal"'';
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    top.self.modules.service.dns-records
    (lib.modules.importApply ../mesh/service-module.nix top)
    (lib.modules.importApply ./clients.nix top)
    ({options, ...}: {
      config = lib.optionalAttrs (options ? idr.stateDirectories) {
        idr.stateDirectories.default = mkIf (!postgres) "/var/lib/private/${instance}";
      };
    })
    (top.idr-lib.blockSecretRotation "Use overlapping PostgreSQL logins to rotate the database credential for acme-dns ${unit}."
      (password ++ lib.optional (postgres && isSecret database.connection) database.connection))
  ];

  options.idr.acme-dns = {
    package = lib.mkPackageOption pkgs "acme-dns" {};
    settings = mkOption {
      description = "Native acme-dns config.cfg sections as TOML attributes. Secrets supply their contents at startup, or their credential paths for the API certificate and key.";
      type = types.submodule {
        freeformType = types.lazyAttrsOf native;
        options = {
          general = mkOption {
            description = "Authoritative DNS listener and challenge zone.";
            type = types.submodule {
              freeformType = types.lazyAttrsOf native;
              options = {
                domain = mkOption {
                  type = name;
                  description = "Zone served by acme-dns, without a trailing dot.";
                };
                nsname = mkOption {
                  type = name;
                  description = "Primary nameserver in the SOA, without a trailing dot.";
                };
                nsadmin = mkOption {
                  type = name;
                  description = "SOA administrator mailbox, with a dot in place of the @ sign.";
                };
                listen = mkOption {
                  type = types.str;
                  default = ":53";
                  description = "DNS bind address and port, with brackets around IPv6 addresses.";
                };
                protocol = mkOption {
                  type = types.enum ["both" "both4" "both6" "udp" "udp4" "udp6" "tcp" "tcp4" "tcp6"];
                  default = "both";
                  description = "DNS transports and optional address family.";
                };
                records = mkOption {
                  type = types.listOf types.str;
                  default = ["${general.domain}. NS ${general.nsname}."];
                  defaultText = lib.literalMD "One NS record for the configured nameserver.";
                  description = "Static DNS records in zone file syntax in addition to dynamic TXT records and the SOA.";
                };
              };
            };
          };
          api = mkOption {
            default = {};
            description = "Private registration and update API.";
            type = types.submodule {
              freeformType = types.lazyAttrsOf native;
              options = {
                ip = mkOption {
                  type = types.str;
                  default =
                    if cfg.clients == {}
                    then "127.0.0.1"
                    else "[::]";
                  defaultText = lib.literalMD "Loopback, or all interfaces when mesh clients are declared.";
                  description = "API bind address. Enclose IPv6 addresses in brackets.";
                };
                port = mkOption {
                  type = types.coercedTo (types.strMatching "[0-9]+") lib.toIntBase10 port;
                  default = 8080;
                  description = "API TCP port.";
                };
                tls = mkOption {
                  type = types.enum ["none" "cert"];
                  default = "none";
                  description = "Use the private network alone or serve HTTPS with a pre-issued certificate.";
                };
                tls_cert_fullchain = mkOption {
                  type = types.nullOr (types.oneOf [types.path types.nonEmptyStr top.idr-lib.types.secret]);
                  default = null;
                  description = "PEM certificate chain for HTTPS, as a path or a secret.";
                };
                tls_cert_privkey = mkOption {
                  type = types.nullOr top.idr-lib.types.secret;
                  default = null;
                  description = "Secret containing the private key for the API certificate.";
                };
                disable_registration = mkOption {
                  type = types.bool;
                  default = true;
                  description = "Disable /register. Existing accounts can still update their TXT records.";
                };
              };
            };
          };
          database = mkOption {
            default = {};
            description = "Database holding registrations and challenge answers.";
            type = types.submodule {
              freeformType = types.lazyAttrsOf native;
              options = {
                engine = mkOption {
                  type = types.enum ["sqlite" "postgres"];
                  default = "sqlite";
                  description = "Database driver.";
                };
                connection = mkOption {
                  type = types.either types.nonEmptyStr top.idr-lib.types.secret;
                  default = "acme-dns.db";
                  description = "SQLite file relative to the persistent state directory, or a PostgreSQL connection string. Use databasePassword for a password alone.";
                };
              };
            };
          };
        };
      };
    };
    databasePassword = mkOption {
      type = types.nullOr top.idr-lib.types.secret;
      default = null;
      description = "Password alone for a PostgreSQL connection, loaded as PGPASSWORD for the database driver.";
    };
    delegations = mkOption {
      default = {};
      type = types.attrsOf (types.submodule {
        options = {
          subdomain = mkOption {
            type = types.strMatching "[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?";
            description = "Public subdomain label returned by acme-dns registration.";
          };
          ttl = mkOption {
            type = types.ints.u32;
            default = 300;
            description = "TTL of the CNAME offered to the parent zone, in seconds.";
          };
        };
      });
      description = "Challenge registrations by certificate domain without wildcard or trailing dot. Each offers its CNAME in idr.dns.records under the certificate domain.";
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give acme-dns ${unit} a mesh ID or a private network namespace.";
      }
      {
        assertion = postgres || (config.idr.dataDirs.default.path or null) != null;
        message = "Set idr.dataDirs.default.path to persist the acme-dns SQLite database on ${unit}.";
      }
      {
        assertion = (postgres || cfg.databasePassword == null) && (!postgres || database.connection != "acme-dns.db");
        message = "Give acme-dns ${unit} a PostgreSQL connection string for the postgres engine. Use databasePassword only with that engine.";
      }
      {
        assertion = !postgres || isSecret database.connection || builtins.match ".*(password[[:space:]]*=|://[^/]*:[^/]*@).*" (lib.toLower database.connection) == null;
        message = "Keep the acme-dns ${unit} database password in databasePassword or give database.connection as a runtime secret.";
      }
      {
        assertion = dnsPort > 0 && dnsPort <= 65535 && (lib.hasPrefix "udp" general.protocol || dnsPort != api.port);
        message = "Give acme-dns ${unit} a DNS listener with a valid port distinct from the API TCP port.";
      }
      {
        assertion = builtins.match "([^:]*|[[][^]]+[]])" api.ip != null && !apiPublished;
        message = "Keep the acme-dns API of ${unit} private, and bracket IPv6 addresses in api.ip.";
      }
      {
        assertion = !tls || (api.tls_cert_fullchain != null && api.tls_cert_privkey != null);
        message = "Give acme-dns ${unit} a pre-issued tls_cert_fullchain and a secret tls_cert_privkey for api.tls = cert.";
      }
      {
        assertion =
          lib.all (domain: name.check "_acme-challenge.${domain}" && name.check "${cfg.delegations.${domain}.subdomain}.${general.domain}") (lib.attrNames cfg.delegations)
          && lib.allUnique (map lib.toLower (lib.attrNames cfg.delegations));
        message = "Give each acme-dns ${unit} challenge a distinct DNS name without wildcard or trailing dot and a valid delegation target.";
      }
    ];

    idr.acme-dns.settings.logconfig = {
      loglevel = mkDefault "info";
      logformat = mkDefault "json";
    };
    idr.dns.records =
      lib.mapAttrs (domain: entry: {
        name = "_acme-challenge.${domain}.";
        type = "CNAME";
        inherit (entry) ttl;
        records = ["${entry.subdomain}.${general.domain}."];
      })
      cfg.delegations;
    idr.secrets-used = secrets;
    idr.secrets-restarts = lib.unique (map (s: s.restartTarget) secrets);
    idr.mesh.healthChecks = mkIf mesh.enable {
      dns = let
        address = {
          host = probe dnsHost (lib.hasSuffix "4" general.protocol);
          port = dnsPort;
        };
      in
        if tcpOnly
        then {tcp = address;}
        else {
          dns =
            address
            // {
              name = general.domain;
              type = "SOA";
            };
        };
      api =
        if tls
        then {
          tcp = {
            inherit (api) port;
            host = apiHost;
          };
        }
        else {
          http = {
            inherit (api) port;
            host = apiHost;
            path = "/health";
          };
        };
    };
    idr.telemetry.alerts.idr-acme-dns = mkIf config.idr.telemetry.collecting {
      language = "logql";
      rules = lib.mapAttrsRecursive (_: mkDefault) {
        IdrAcmeDnsStorageErrors = {
          expr = ''sum by (machine, source) (count_over_time({${own}} |~ "Error in registration|Error while trying to (get|update) record|Error in DB upgrade" [5m])) > 0'';
          annotations.summary = "acme-dns {{ $labels.source }} on {{ $labels.machine }} cannot read or update the challenge database.";
        };
        IdrAcmeDnsUpdateDenied = {
          expr = ''sum by (machine, source) (count_over_time({${own}} |~ "Error while trying to get user|Update not allowed from IP|Subdomain mismatch" [5m])) >= 3'';
          annotations.summary = "acme-dns {{ $labels.source }} on {{ $labels.machine }} repeatedly refused updates.";
        };
      };
    };
    process.argv =
      [start (lib.getExe cfg.package) runtime]
      ++ lib.optionals postgres ["--pgbench" (lib.getExe' pkgs.postgresql "pgbench")];
    systemd.service = {
      description = "ACME DNS challenge authority ${unit}";
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        RestartSec = 5;
        RuntimeDirectory = instance;
        RuntimeDirectoryMode = "0700";
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        WorkingDirectory = state;
        AmbientCapabilities = lib.optional (dnsPort < 1024 || api.port < 1024) "CAP_NET_BIND_SERVICE";
        LoadCredential =
          rendered.credentials
          ++ lib.mapAttrsToList (key: file: "${key}:${file.path}") files
          ++ lib.optional (cfg.databasePassword != null) "password:${cfg.databasePassword.path}";
        ExecStartPre = [(rendered.render "${runtime}/settings.json")];
      };
    };
  };
}
