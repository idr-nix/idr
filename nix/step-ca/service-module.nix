# step-ca, a private certificate authority. Its own
# configuration, ca.json, takes a secret at any leaf, which the machine
# renders into the file at run time; the signing key and its password reach
# it as secrets. A reload applies a changed configuration or key.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isSecret;
  cfg = config.idr.step-ca;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  # The dynamic user, which names the state directory too, of at most 31
  # characters, as user names are.
  instance = top.idr-lib.boundedName {
    prefix = "step-ca-";
    name = unit;
  };
  state = "/var/lib/${instance}";

  isObject = value: lib.isAttrs value && !(value ? outPath) && !(isSecret value);
  secretsIn = value:
    if isSecret value
    then [value]
    else if isObject value
    then lib.concatMap secretsIn (lib.attrValues value)
    else if lib.isList value
    then lib.concatMap secretsIn value
    else [];
  variable = secret: "IDR_SECRET_${builtins.substring 0 16 (builtins.hashString "sha256" (toString secret.path))}";
  marked = value:
    if isSecret value
    then "@@${variable value}@@"
    else if isObject value
    then lib.mapAttrs (_: marked) value
    else if lib.isList value
    then map marked value
    else value;
  # A new project's public signing chain arrives after the shell has
  # collected the secret inputs. Force its path only when rendering ca.json.
  certificates = {
    root = "${cfg.rootCertificate}";
    crt =
      if cfg.certificate != null
      then "${cfg.certificate}"
      else if managedSigner
      then "${pkgs.runCommand "step-ca-intermediate.pem" {
          nativeBuildInputs = [pkgs.openssl];
          root = cfg.rootCertificate;
          chain = cfg.key.certificate.caChain;
        } ''
          openssl verify -no_check_time -trusted "$root" -untrusted "$chain" "$chain"
          cp "$chain" "$out"
        ''}"
      else cfg.key.certificate.caChain or (throw "step-ca on ${unit}: set certificate or use a key declared with generate.ca.");
  };
  template = pkgs.writeText "${instance}-ca.json" (builtins.toJSON (marked cfg.settings));
  render = pkgs.writers.writeNu "step-ca-render" ''
    # Prints ca.json with the text of each secret, which the environment
    # holds, as a JSON string in place of its marker.
    def main [template: path] {
      $env | columns | where ($it | str starts-with "IDR_SECRET_") | reduce --fold (open --raw $template) {|variable, text|
        $text | str replace --all $'"@@($variable)@@"' ($env | get $variable | str replace --regex '\n+$' "" | to json --raw)
      }
    }
  '';
  # The client's proxy can listen before Patroni has elected a primary
  # or created the client database. step-ca exits on its first failed query.
  db = cfg.settings.db;
  localPostgres =
    (db.type or null)
    == "postgresql"
    && lib.isString (db.dataSource or null)
    && lib.any (client: db.dataSource == client.url || lib.hasPrefix "${client.url}?" db.dataSource)
    (lib.attrValues (config.idr.postgresql-client or {}));
  waitForDatabase = pkgs.writers.writeNu "step-ca-wait-for-postgresql" ''
    $env.PGCONNECT_TIMEOUT = "3"
    loop {
      if (^${lib.getExe' pkgs.postgresql "psql"} -Xqw -d ${lib.escapeShellArg db.dataSource} -c "SELECT 1" | complete).exit_code == 0 { return }
      sleep 1sec
    }
  '';
  settingsSecrets = secretsIn (removeAttrs cfg.settings ["root" "crt"]);
  configFile = config.idr.secrets.step-ca;
  retry = pkgs.writers.writeNu "step-ca-retry" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.systemd pkgs.coreutils])];
  } (builtins.readFile ./retry.nu);
  secrets = [cfg.key] ++ lib.optional (cfg.password != null) cfg.password;
  managedSigner = cfg.key ? certificate.caChain && !cfg.key.certificate.isRoot && cfg.certificate == null && cfg.password == null;
  inMesh = config.idr.mesh.enable;
  cluster = "${config.idr.mesh.id}-step-ca";
  metricsPort =
    if cfg.port == 9001
    then 9000
    else 9001;
  metrics = let
    listener = cfg.settings.metricsAddress or null;
    parts =
      if lib.isString listener
      then builtins.match "(.*):([0-9]+)" listener
      else null;
    host = lib.removePrefix "[" (lib.removeSuffix "]" (lib.head parts));
    address =
      if lib.elem host ["" "localhost"]
      then "127.0.0.1"
      else top.idr-lib.listenerAddress host;
  in
    if parts == null || address == null
    then null
    else {
      inherit address;
      port = lib.toIntBase10 (lib.last parts);
    };
  json =
    (top.idr-lib.types.jsonMergedBy {
      # Provisioners merge by name, as step-ca tells them apart.
      key = loc:
        if lib.length loc >= 2 && lib.drop (lib.length loc - 2) (lib.filter lib.isString loc) == ["authority" "provisioners"]
        then "name"
        else null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    })
    .json;
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "The step-ca signing key and its password must match the deployed certificate and key file."
      (lib.optionals (!managedSigner) secrets))
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    ./alerts.nix
    top.self.modules.service.envoy-gateways
    (lib.modules.importApply ./certificates.nix top)
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${instance}";};})
  ];

  options.idr.step-ca = {
    package = mkOption {
      type = types.package;
      default =
        if (cfg.settings.ssh or null) != null && !lib.elem (cfg.settings.metricsAddress or null) [null ""]
        then
          pkgs.step-ca.overrideAttrs (old: {
            patches = (old.patches or []) ++ [./ssh-metrics.patch];
          })
        else pkgs.step-ca;
      defaultText = lib.literalMD "`pkgs.step-ca`, with a fix for the metrics of refused SSH certificate requests when `settings` has both `ssh` and `metricsAddress`";
      description = "step-ca.";
    };
    port = mkOption {
      type = types.port;
      default = 9000;
      description = "Port of step-ca's HTTPS API in its network namespace.";
    };
    rootCertificate = mkOption {
      type = types.path;
      description = "The root certificate, in PEM, which the authority's clients trust.";
    };
    certificate = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "The signing certificate in PEM, an intermediate of `rootCertificate` or the root itself. Leave null to follow the chain of a signing key declared with `generate.ca`.";
    };
    key = mkOption {
      type = top.idr-lib.types.secret;
      description = "The signing key of `certificate`, in PEM, encrypted with `password` or not.";
    };
    password = mkOption {
      type = types.nullOr top.idr-lib.types.secret;
      default = null;
      description = "The password of an encrypted `key`.";
    };
    gateways = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["public"];
      description = ''
        Ingress gateways of `idr.envoy.gateways`, by their names there, that
        pass the TLS of `settings.dnsNames` on their `https` listener through
        to step-ca, whose clients check its own certificate.
      '';
    };
    settings = mkOption {
      type = types.attrsOf json;
      apply = settings: settings // lib.optionalAttrs (cfg.certificate == null) certificates;
      default = {};
      example = lib.literalExpression ''
        {
          dnsNames = ["ca.example.com"];
          authority.provisioners = [{type = "ACME"; name = "acme";}];
        }
      '';
      description = ''
        step-ca's ca.json, where a `settingsSecret` takes a secret at any
        leaf. The module sets `root`, `crt`, `key` and `address`, and keeps
        the database in Badger in the state directory unless `db` names
        another; Badger serves one instance alone. Provisioners merge by
        name. A change applies by a reload. One of `db` or `metricsAddress`,
        or one that opens, closes or moves the plain listener at
        `insecureAddress`, applies by a restart. Adding or removing `ssh`
        with metrics enabled changes the default package and restarts step-ca.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = inMesh || !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "step-ca service ${unit} listens on all addresses. Set idr.mesh.id or join a private namespace with idr.network.join.";
      }
      {
        assertion = inMesh || cfg.gateways == [];
        message = "Enable the mesh on ${unit} to use idr.step-ca.gateways.";
      }
    ];

    idr.step-ca.settings =
      lib.optionalAttrs (cfg.certificate != null) certificates
      // {
        key = toString cfg.key.path;
        address = "[::]:${toString cfg.port}";
        metricsAddress = lib.mkIf config.idr.telemetry.collecting (lib.mkDefault "127.0.0.1:${toString metricsPort}");
        db = lib.mkDefault {
          type = "badgerv2";
          dataSource = "${state}/db";
        };
        # Each request in the journal, with the reason of a refusal.
        logger.format = lib.mkDefault "text";
      };

    idr.telemetry = lib.mkIf (metrics != null) {
      metrics.step-ca = {
        format = "prometheus";
        tcp = metrics;
      };
      alerts.idr-step-ca.rules.IdrStepCaDown = {
        expr = lib.mkDefault ''up{source=${builtins.toJSON unit},endpoint="step-ca"} == 0'';
        for = lib.mkDefault "5m";
        annotations.summary = lib.mkDefault "The collector cannot reach step-ca {{ $labels.source }} on {{ $labels.machine }}.";
      };
    };

    idr.secrets.step-ca = {
      secrets = lib.listToAttrs (map (secret: lib.nameValuePair (variable secret) secret) (lib.unique settingsSecrets));
      exec = "${render} ${template}";
    };
    idr.secrets-used = secrets ++ settingsSecrets;
    # Nothing that it signs outlives its own certificate.
    idr.secrets-certificates.issuing = certificates.crt;
    # A reload keeps the key's password and the database of step-ca's start.
    idr.secrets-reloads = [configFile.reloadTarget cfg.key.reloadTarget];
    idr.secrets-restarts =
      lib.unique (map (secret: secret.restartTarget)
        (lib.optional (cfg.password != null) cfg.password ++ secretsIn cfg.settings.db));

    process.argv =
      [(lib.getExe cfg.package) (toString configFile.path)]
      ++ lib.optionals (cfg.password != null) ["--password-file" (toString cfg.password.path)]
      # step-ca takes another port only for tests, as public authorities use 80.
      ++ lib.optionals (cfg.challengePort != 80) ["--insecure" "--acme-http-port" (toString cfg.challengePort)];

    # Reload only replaces listeners that were already running.
    # insecureAddress has one only while there is a CRL or SCEP to serve.
    systemd.service.restartTriggers = [
      (builtins.toJSON (marked cfg.settings.db))
      (builtins.toJSON (marked (cfg.settings.metricsAddress or null)))
      (builtins.toJSON (let
        address = marked (cfg.settings.insecureAddress or null);
        crl = cfg.settings.crl.enabled or false;
        scep = lib.any (provisioner: lib.toLower (provisioner.type or "") == "scep") (lib.defaultTo [] (cfg.settings.authority.provisioners or null));
      in
        if lib.elem address [null ""]
        then null
        # The database then tells whether there is a SCEP provisioner. One that
        # is no longer declared may be gone from it since the start.
        else if cfg.settings.authority.enableAdmin or false
        then [address crl (scep && !crl)]
        else if crl || scep
        then address
        else null))
    ];
    systemd.service.serviceConfig = {
      User = instance;
      Group = instance;
      SupplementaryGroups = lib.unique (map (secret: secret.group) ([configFile] ++ secrets));
      StateDirectory = instance;
      StateDirectoryMode = "0700";
      ExecStartPre = lib.mkIf localPostgres (lib.mkAfter [waitForDatabase]);
      TimeoutStartSec = lib.mkIf localPostgres (lib.mkDefault 150);
      ExecReload = "${lib.getExe' pkgs.coreutils "kill"} -HUP $MAINPID";
    };

    # Over TLS, as step-ca logs a connection that closes before it, without
    # its certificate's names, which the authority's own clients check.
    # As step-ca's user, which may signal it.
    idr.network.units = lib.optional (!inMesh) "retry";
    systemd.service.wants = lib.optional (!inMesh) "${unit}-retry.service";
    systemd.services.retry = {
      description = "Reloads of ${unit} for its disabled provisioners";
      after = lib.optional (!inMesh) "${unit}.service";
      unitConfig.StopWhenUnneeded = lib.mkIf (!inMesh) true;
      serviceConfig = {
        ExecStart = "${retry} ${toString cfg.port} ${unit}.service";
        User = instance;
        Group = instance;
        Restart = "always";
        RestartSec = 30;
      };
    };

    idr.mesh = lib.mkIf inMesh {
      units = ["retry"];
      healthChecks.api.exec = lib.mkDefault [(lib.getExe pkgs.curl) "--fail" "--silent" "--output" "/dev/null" "--insecure" "--max-time" "3" "https://[::1]:${toString cfg.port}/health"];
      peers = lib.listToAttrs (map (name:
        lib.nameValuePair config.idr.envoy.gateways.${name}.id {
          inbound.https = {
            proto = "tcp";
            inherit (cfg) port;
          };
        })
      cfg.gateways);
    };
    idr.envoy.gateways = lib.genAttrs (lib.optionals inMesh cfg.gateways) (_: {
      ingress.envoy = {
        meshClusters.${cluster} = {
          peer = config.idr.mesh.id;
          inherit (cfg) port;
        };
        resources.listeners = [
          {
            name = "https";
            filter_chains = [
              {
                name = cluster;
                filters = [
                  {
                    name = "envoy.filters.network.tcp_proxy";
                    typed_config = {
                      "@type" = "type.googleapis.com/envoy.extensions.filters.network.tcp_proxy.v3.TcpProxy";
                      stat_prefix = cluster;
                      inherit cluster;
                    };
                  }
                ];
              }
            ];
            filter_chain_matcher.matcher_tree.custom_match.typed_config.domain_matchers = [
              {
                domains = cfg.settings.dnsNames or [];
                on_match.action = {
                  name = cluster;
                  typed_config = {
                    "@type" = "type.googleapis.com/google.protobuf.StringValue";
                    value = cluster;
                  };
                };
              }
            ];
          }
        ];
      };
    });
  };
}
