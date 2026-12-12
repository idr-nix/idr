top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  cfg = config.idr.niks3;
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
  inherit (import ../mesh/paths.nix {inherit lib;}) shared;
  holdsLease = pkgs.writers.writeNu "niks3-gc-lease" ''
    let lease = try { open /run/idr-mesh/leases/gc.json } catch { exit 1 }
    if not ($lease.version == 1 and $lease.held == true and $lease.until * 1_000_000_000 > (date now | into int)) {
      exit 1
    }
  '';
  passfile = lib.optional (cfg.databasePassword != null) config.idr.secrets.niks3-database-passfile;
  signingKey = name: "niks3-signing-key-${builtins.substring 0 16 (builtins.hashString "sha256" name)}";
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
  hardening = {
    UMask = "0077";
    NoNewPrivileges = true;
    PrivateTmp = true;
    PrivateDevices = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    ProtectKernelModules = true;
    ProtectKernelTunables = true;
    ProtectControlGroups = true;
    RestrictNamespaces = true;
    RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
  };
  assertion = condition: message: {
    assertion = condition;
    message = "idr.niks3 (${unit}): ${message}";
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [top.self.modules.service.mesh top.self.modules.service.telemetry (lib.modules.importApply ./ingress.nix top)];
  options.idr.niks3 = import ./options.nix {
    inherit flags lib oidc pkgs;
    inherit (top) idr-lib;
  };

  config = {
    assertions = [
      (assertion (lib.all given ["s3-endpoint" "s3-bucket" "api-token-path"]) "settings needs s3-endpoint, s3-bucket and api-token-path.")
      (assertion (!given "api-token" && !given "s3-secret-key") "give the API token and the S3 secret key as files, in settings.api-token-path and settings.s3-secret-key-path.")
      # niks3 takes every verified certificate for an administrator when no
      # subject is bound.
      (assertion (!(given "tls-client-ca" || given "mtls-proxy-header") || given "mtls-bound-subject") "with client certificates, name the subjects that administer the cache in settings.mtls-bound-subject.")
      # niks3 serves reads to everyone until a rule grants read. A file given
      # in settings.oidc-config itself is not read here.
      (assertion (!readProxy || !rulesKnown || cfg.public || asksReaders) "the read proxy would serve everyone: grant read in a rule of oidc, as write or admin alone leaves reading open, or set public = true.")
      (assertion (!readProxy || !rulesKnown || !cfg.public || !asksReaders) "public is set, but niks3 asks every reader for a token, as a rule of oidc grants read or settings.mtls-bound-subject-read is set.")
      (assertion (lib.all (name: builtins.match "[^:[:space:]]+" name != null) (lib.attrNames cfg.signingKeys)) "the names in signingKeys have no colon and no space.")
    ];

    idr.niks3.settings = {
      http-addr = "[::]:${toString cfg.port}";
      oidc-config = lib.mkIf oidc.enabled "${oidc.file}";
      sign-key-path = lib.mkIf (cfg.signingKeys != {}) (map (name: config.idr.secrets.${signingKey name}) (lib.attrNames cfg.signingKeys));
    };
    idr.niks3.gc.settings = {
      server-url = lib.mkDefault "${
        if given "tls-cert"
        then "https"
        else "http"
      }://[::1]:${toString cfg.port}";
      auth-token-path = lib.mkDefault (cfg.settings.api-token-path or null);
    };
    idr.secrets = lib.mkMerge [
      (lib.mapAttrs' (name: key:
        lib.nameValuePair (signingKey name) {
          secrets.KEY = key;
          template = "${name}:$KEY";
        })
      cfg.signingKeys)
      # pgx reads a password file in libpq's format, in which the fields
      # escape `\` and `:`.
      (lib.mkIf (cfg.databasePassword != null) {
        niks3-database-passfile = {
          secrets.PASSWORD = cfg.databasePassword;
          exec = pkgs.writers.writeNu "niks3-database-passfile" ''
            $"*:*:*:*:($env.PASSWORD | str replace --all '\' '\\' | str replace --all ':' '\:')"
          '';
        };
      })
    ];

    idr.secrets-used = lib.unique (secrets ++ lib.attrValues cfg.signingKeys ++ lib.optional (cfg.databasePassword != null) cfg.databasePassword ++ lib.optionals cfg.gc.enable gc.secrets);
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
    idr.mesh.leases = lib.optional cfg.gc.enable "gc";
    idr.mesh.healthChecks.ready =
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

    process.argv = [(lib.getExe' cfg.package "niks3-server")] ++ server.args;
    notificationProtocol.systemd = true;
    systemd.service = {
      description = "niks3 binary cache ${unit}";
      environment.PGPASSFILE = lib.mkIf (passfile != []) "/run/credentials/${unit}.service/database-passfile";
      serviceConfig =
        hardening
        // {
          DynamicUser = lib.mkDefault true;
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
        serviceConfig =
          hardening
          // {
            Type = "oneshot";
            DynamicUser = true;
            NetworkNamespacePath = "/run/idr-mesh-netns/${unit}/namespace";
            InaccessiblePaths = ["/run/nscd"];
            BindReadOnlyPaths = ["-${shared unit config.idr.mesh}/leases:/run/idr-mesh/leases"];
            ExecCondition = "${holdsLease}";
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
