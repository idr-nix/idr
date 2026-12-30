top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  cfg = config.idr.niks3;
  mesh = config.idr.mesh;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  flags = import ./flags.nix {
    inherit lib;
    inherit (top) idr-lib;
  };
  oidc = import ./oidc.nix {
    inherit lib pkgs;
    inherit (top) idr-lib;
    cfg = cfg.oidc;
    credentials = "/run/credentials/${unit}.service";
  };
  server = flags.render unit cfg.settings;
  gc = flags.render "${unit}-gc" cfg.gc.settings;
  holdsLease = pkgs.writers.writeNu "niks3-gc-lease" ''
    let lease = try { open /run/idr-mesh/leases/gc.json } catch { exit 1 }
    if not ($lease.version == 1 and $lease.held == true and $lease.until * 1_000_000_000 > (date now | into int)) {
      exit 1
    }
  '';
  passfile = lib.optional (cfg.databasePassword != null) config.idr.secrets.niks3-database-passfile;
  # A generated Nix key already carries its generation-specific name.
  native = key: key.source.rotationKey.nixSigningKey or false;
  legacy = lib.filterAttrs (_: key: !native key) cfg.signingKeys;
  signingKey = name: key:
    if native key
    then key
    else
      top.idr-lib.secretFrom "svc-${unit}--niks3-signing-key-${builtins.substring 0 16 (builtins.hashString "sha256" name)}" {
        secrets.KEY = key;
        template = "${name}:$KEY";
      };
  secrets = server.secrets ++ lib.attrValues oidc.secrets ++ passfile;
  restarts = lib.unique (map (secret: secret.restartTarget) secrets);
  given = name: !(builtins.elem (cfg.settings.${name} or null) [null "" []]);
  serverUrl = cfg.settings.server-url or null;
  serverHost =
    if lib.isString serverUrl
    then builtins.match "https?://([^:/?#@]+)(:[0-9]+)?(/.*)?" serverUrl
    else null;
  readProxy = builtins.elem (cfg.settings.enable-read-proxy or false) [true "true"];
  asksReaders = oidc.grantsRead || given "mtls-bound-subject-read";
  rulesKnown = oidc.enabled || !given "oidc-config";
  assertion = condition: message: {
    assertion = condition;
    message = "idr.niks3 (${unit}): ${message}";
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (lib.modules.importApply ./ingress.nix top)
    (lib.modules.importApply ./alerts.nix top)
    (top.idr-lib.blockSecretRotation "Publish a new named signing key to the readers of ${unit} before switching the cache to it."
      (lib.filter (s: top.idr-lib.isSecret s && !native s) (lib.toList (cfg.settings.sign-key-path or []))))
    (top.idr-lib.blockSecretRotation "The niks3 server ${unit} accepts one administrative API token. Coordinate its replacement with the callers."
      (lib.filter top.idr-lib.isSecret (lib.toList (cfg.settings.api-token-path or []))))
  ];
  options.idr.niks3 = import ./options.nix {
    inherit flags lib oidc pkgs;
    inherit (top) idr-lib;
  };

  config = {
    assertions = [
      (assertion (!lib.elem config.idr.network.namespace ["root" "physical"]) "set idr.mesh.id or use idr.network.join to place the cache in a private namespace.")
      (assertion (mesh.enable || cfg.ingress.gateways == []) "ingress.gateways requires the mesh.")
      (assertion (lib.all given ["s3-endpoint" "s3-bucket" "api-token-path"]) "settings needs s3-endpoint, s3-bucket and api-token-path.")
      (assertion (!given "api-token" && !given "s3-secret-key") "give the API token and the S3 secret key as files, in settings.api-token-path and settings.s3-secret-key-path.")
      # niks3 takes every verified certificate for an administrator when no
      # subject is bound.
      (assertion (!(given "tls-client-ca" || given "mtls-proxy-header") || given "mtls-bound-subject") "with client certificates, name the subjects that administer the cache in settings.mtls-bound-subject.")
      # niks3 serves reads to everyone until a rule grants read. A file given
      # in settings.oidc-config itself is not read here.
      (assertion (!readProxy || !rulesKnown || cfg.public || asksReaders) "the read proxy would serve everyone: grant read in a rule of oidc, as write or admin alone leaves reading open, or set public = true.")
      (assertion (!readProxy || !rulesKnown || !cfg.public || !asksReaders) "public is set, but niks3 asks every reader for a token, as a rule of oidc grants read or settings.mtls-bound-subject-read is set.")
      (assertion (lib.all (name: builtins.match "[^:[:space:]]+" name != null) (lib.attrNames legacy)) "the names in signingKeys have no colon and no space.")
    ];

    idr.niks3.settings = {
      http-addr = "[::]:${toString cfg.port}";
      oidc-config = lib.mkIf oidc.enabled "${oidc.file}";
      sign-key-path = lib.mkIf (cfg.signingKeys != {}) (lib.mapAttrsToList signingKey cfg.signingKeys);
    };
    idr.niks3.client = {
      url = serverUrl;
      cacheUrl =
        if given "cache-url"
        then cfg.settings.cache-url
        else if readProxy
        then cfg.client.url
        else null;
      # sign-key-path includes signingKeys as well as directly supplied keys.
      publicKeys =
        lib.concatMap (key: lib.optionals (native key) key.publicKeys) (lib.toList (cfg.settings.sign-key-path or []))
        ++ lib.optional (given "sign-program" && given "sign-public-key") (lib.last (lib.toList cfg.settings.sign-public-key));
    };
    idr.niks3.reader = assert lib.assertMsg (cfg.client.cacheUrl != null) "idr.niks3 (${unit}): set settings.cache-url or serve the read proxy at settings.server-url before using reader."; {
      extra-substituters = [cfg.client.cacheUrl];
      extra-trusted-public-keys = cfg.client.publicKeys;
    };
    idr.niks3.gc.settings = {
      server-url = lib.mkDefault "${
        if given "tls-cert"
        then "https"
        else "http"
      }://[::1]:${toString cfg.port}";
      auth-token-path = lib.mkDefault (cfg.settings.api-token-path or null);
    };
    # pgx reads a password file in libpq's format, in which the fields
    # escape `\` and `:`.
    idr.secrets = lib.mkIf (cfg.databasePassword != null) {
      niks3-database-passfile = {
        secrets.PASSWORD = cfg.databasePassword;
        exec = pkgs.writers.writeNu "niks3-database-passfile" ''
          $"*:*:*:*:($env.PASSWORD | str replace --all '\' '\\' | str replace --all ':' '\:')"
        '';
      };
    };

    idr.secrets-used = secrets ++ lib.optional (cfg.databasePassword != null) cfg.databasePassword ++ lib.optionals cfg.gc.enable gc.secrets;
    # niks3 reads its credentials when it starts, so a changed secret
    # restarts it.
    idr.secrets-restarts = restarts;
    idr.telemetry.metrics.niks3 = {
      format = "prometheus";
      tcp = {
        address = "::1";
        inherit (cfg) port;
        tls = lib.mkIf (given "tls-cert") {
          serverName = lib.mkIf (serverHost != null) (lib.mkDefault (lib.head serverHost));
        };
      };
    };
    idr.network.units = lib.optional cfg.gc.enable "gc";
    idr.mesh = lib.mkIf mesh.enable {
      leases = lib.optional cfg.gc.enable "gc";
      healthChecks.ready =
        if given "tls-cert"
        then {
          # The server's certificate names the cache's host, not ::1, and the
          # probe asks only its own instance.
          exec = [(lib.getExe pkgs.curl) "-q" "--globoff" "--noproxy" "*" "--insecure" "--fail" "--silent" "--show-error" "--output" "/dev/null" "https://[::1]:${toString cfg.port}/readyz"];
        }
        else {
          http = {
            inherit (cfg) port;
            path = "/readyz";
          };
        };
    };

    process.argv = [(lib.getExe' cfg.package "niks3-server")] ++ server.args;
    notificationProtocol.systemd = true;
    systemd.service = {
      description = "niks3 binary cache ${unit}";
      environment.PGPASSFILE = lib.mkIf (passfile != []) "/run/credentials/${unit}.service/database-passfile";
      serviceConfig = {
        LoadCredential =
          server.credentials
          ++ lib.mapAttrsToList (name: secret: "${name}:${toString secret.path}") oidc.secrets
          ++ map (secret: "database-passfile:${toString secret.path}") passfile;
        Restart = "always";
        RestartSec = "10s";
        # The server migrates its database before it reports ready, and
        # bounds its other startup steps itself. A migration that systemd
        # ended would start over at every restart, so the limit is far above
        # what one takes.
        TimeoutStartSec = lib.mkDefault "24h";
      };
    };

    systemd.services = lib.mkIf cfg.gc.enable {
      gc = {
        description = "niks3 garbage collection for ${unit}";
        # Not one of idr.mesh.units, which start with the server, and it
        # does not start a server that was stopped.
        requisite = ["${unit}.service"];
        after = ["${unit}.service"] ++ gc.restarts;
        wants = gc.restarts;
        serviceConfig = {
          Type = "oneshot";
          BindReadOnlyPaths = lib.mkIf mesh.enable ["-${mesh.sharedDirectory}/leases:/run/idr-mesh/leases"];
          ExecCondition = lib.mkIf mesh.enable "${holdsLease}";
          LoadCredential = gc.credentials;
          ExecStart = config.systemd.lib.escapeSystemdExecArgs ([(lib.getExe' cfg.package "niks3") "gc"] ++ gc.args);
        };
      };
    };
    systemd.timers = lib.mkIf cfg.gc.enable {
      gc = {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnCalendar = cfg.gc.schedule;
          RandomizedDelaySec = cfg.gc.randomizedDelaySec;
          Persistent = true;
        };
      };
    };
  };
}
