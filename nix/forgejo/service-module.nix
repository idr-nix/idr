top: {
  config,
  lib,
  systemdPackage,
  options,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isSecret;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  cfg = config.idr.forgejo;
  mesh = config.idr.mesh;
  unit = config.systemd.unitName;
  instance = top.idr-lib.boundedName {
    prefix = "forgejo-";
    name = unit;
  };
  shared = cfg.ha != null;
  mount = "/srv/${instance}";
  state =
    if shared
    then "${mount}/data"
    else "/var/lib/${instance}";
  runtime = "/run/${instance}";
  primary = "${runtime}/primary.ini";
  web = "${runtime}/app.ini";
  forge = lib.getExe cfg.package;
  opt = type: default: description: mkOption {inherit type default description;};
  names = opt (types.listOf types.str) [];
  grantOf = name:
    if name == null
    then null
    else config.idr.envoy.gateways.${name}.egress.forwardProxy or null;
  grant = grantOf cfg.egress.gateway;
  webhookGrant = grantOf cfg.egress.webhookGateway;
  proxy = grant.url or null;
  webhookProxy = webhookGrant.url or null;
  # Clients send the name without the root's trailing dot.
  hostnames = grant: map (name: lib.toLower (lib.removeSuffix "." name)) grant.hostnames;
  allowed = grant: lib.mkIf (grant.hostnames != []) (lib.mkDefault (lib.concatStringsSep "," (hostnames grant)));
  # NO_PROXY takes a name for all names below it too. The mesh does not, and
  # a granted host among them has no way but the proxy.
  direct = name: !(lib.any (lib.hasSuffix ".${name}") (hostnames grant));
  noProxy = lib.concatStringsSep "," (
    ["localhost" "127.0.0.1" "::1" ".mesh"]
    ++ map (lib.removePrefix "*") (lib.filter direct (lib.concatMap (peer: peer.names) (lib.attrValues config.idr.mesh.peers)))
  );
  db =
    if cfg.postgresqlClient == null
    then null
    else config.idr.postgresql-client.${cfg.postgresqlClient};
  settings =
    lib.recursiveUpdate {
      server = {
        DISABLE_SSH = !(cfg.settings.server.START_SSH_SERVER);
        ROOT_URL = local;
        LOCAL_ROOT_URL = local;
      };
      # Forgejo's default list of public addresses refuses every host name that
      # goes to a proxy. The gateway refuses addresses that are not public, but
      # sees every delivery only with these PROXY_HOSTS.
      webhook = lib.optionalAttrs (webhookGrant.allowPublic or false && cfg.settings.webhook.PROXY_HOSTS == "**") {ALLOWED_HOST_LIST = "*";};
    }
    cfg.settings;
  absolute = parent: path:
    if lib.hasPrefix "/" path
    then path
    else "${parent}/${path}";
  hooks = absolute (absolute state settings.server.APP_DATA_PATH) (settings.git.HOME_PATH or "home") + "/hooks";
  port = settings.server.HTTP_PORT;
  local = "http://127.0.0.1:${toString port}/";
  hasSSH = settings.server.START_SSH_SERVER;
  entries = lib.concatLists (lib.mapAttrsToList (section: attrs: lib.mapAttrsToList (key: value: {inherit section key value;}) attrs) settings);
  auth = lib.concatMap (s: lib.attrValues s.settings) (lib.attrValues cfg.authSources);
  secrets = lib.filter isSecret (map (e: e.value) entries ++ auth ++ map (u: u.password) (lib.attrValues cfg.users)) ++ resources.actionSecrets;
  # Candidates have different unit and secret paths. Number credentials
  # in declaration order so both the plan and the sealed inputs agree.
  pathKey = s: builtins.hashString "sha256" (toString s.path);
  byPath = lib.listToAttrs (map (s: lib.nameValuePair (pathKey s) s) secrets);
  loaded = map (key: byPath.${key}) (lib.unique (map pathKey secrets));
  keys = lib.listToAttrs (lib.imap0 (i: s: lib.nameValuePair (pathKey s) "secret-${toString i}") loaded);
  keyOf = s: keys.${pathKey s};
  credential = s: "/run/credentials/${unit}.service/${keyOf s}";
  resources = import ./resources.nix {
    inherit top lib pkgs cfg;
    credential = keyOf;
    base = "${local}api/v1";
  };
  # Forgejo silently ignores unknown fields. A mistyped push restriction
  # could open a branch before the provisioner's readback reports the error.
  plan =
    if resources.hasProtections && cfg.package ? data
    then
      pkgs.writeTextFile {
        name = "forgejo.json";
        text = builtins.toJSON resources.plan;
        checkPhase = ''
          ${lib.getExe pkgs.buildPackages.jq} -e --slurpfile api ${cfg.package.data}/templates/swagger/v1_json.tmpl '
            $api[0].definitions.EditBranchProtectionOption.properties as $fields |
            all((.users[], .organizations[]) | .repositories[] | .branchProtections[]? | select(. != null) | to_entries[];
              ($fields[.key].type // error("Unknown Forgejo branch protection field: " + .key)) as $expected |
              if $expected == (.value | if type == "number" then "integer" else type end)
              then true else error("Expected " + $expected + " for Forgejo branch protection field " + .key) end)
          ' "$out" >/dev/null
        '';
      }
    else pkgs.writers.writeJSON "forgejo.json" resources.plan;
  native = [
    "security.SECRET_KEY"
    "security.INTERNAL_TOKEN"
    "server.LFS_JWT_SECRET"
    "oauth2.JWT_SECRET"
    "database.PASSWD"
    "mailer.PASSWD"
    "mailer.PASSWORD"
    "email.incoming.PASSWORD"
    "email.incoming.PASSWD"
    "indexer.ISSUE_INDEXER_PASSWD"
  ];
  env = lib.listToAttrs (map (
      e: let
        file = isSecret e.value;
        uri = file && lib.elem "${e.section}.${e.key}" native;
        section =
          if e.section == "DEFAULT"
          then ""
          else e.section;
        key = "FORGEJO__${section}__${e.key}";
      in
        if uri
        then lib.nameValuePair "${key}_URI" "file:${credential e.value}"
        else if file
        then lib.nameValuePair "${key}__FILE" (credential e.value)
        else
          lib.nameValuePair key (
            if lib.isBool e.value
            then lib.boolToString e.value
            else toString e.value
          )
    )
    entries);
  generate = section: key:
    lib.optionalString (!((settings.${section} or {}) ? ${key} || (settings.${section} or {}) ? ${key + "_URI"})) ''
      if not ("${state}/${key}" | path exists) {
        ^${forge} generate secret ${key} | save -f ${state}/${key}.new
        mv -f ${state}/${key}.new ${state}/${key}
      }
      $values = ($values | insert FORGEJO__${section}__${key}_URI "file:${state}/${key}")
    '';
  # The machine can record a rotated secret before the running service
  # receives it. Check the credential snapshot used by this process.
  check =
    if mesh.enable
    then lib.init mesh.declarations.forgejo.check ++ ["${runtime}/loaded.json"]
    else ["--local"];
  start = pkgs.writers.writeNu "forgejo-start" ''
    cd ${state}
    let check = ${builtins.toJSON check}
    ${lib.optionalString mesh.enable ''
      run-external $check.0 seal ($check | last) ${plan} ...(${builtins.toJSON (map credential loaded)})
    ''}
    mut values = open ${pkgs.writers.writeJSON "forgejo-env.json" env}
    ${generate "security" "SECRET_KEY"}
    ${generate "security" "INTERNAL_TOKEN"}
    ${generate "oauth2" "JWT_SECRET"}
    ${generate "server" "LFS_JWT_SECRET"}
    "" | save -f ${web}
    with-env $values { ^${cfg.package}/bin/environment-to-ini --config ${web} }
    with-env {FORGEJO__database__HOST_REPLICA: ""} {
      ^${cfg.package}/bin/environment-to-ini --config ${web} --out ${primary}
    }
    ^${forge} --config ${primary} migrate
    exec ${lib.getExe top.self.packages.${system}.idr-forgejo} ${plan} ${forge} ${primary} ${web} ${runtime}/apply.prom ...$check
  '';
  storage = "${unit}-storage";
  attach = "${storage}-ceph-${
    if shared
    then cfg.ha.client
    else ""
  }-attach";
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = with top.self.modules.service; [
    preset
    telemetry
    envoy-gateways
    (lib.modules.importApply ./gateways.nix top)
    (top.idr-lib.blockSecretRotation "Forgejo on ${unit} reads local account passwords only when creating users."
      (map (user: user.password) (lib.attrValues cfg.users)))
    (top.idr-lib.blockSecretRotation "Forgejo on ${unit} needs security.SECRET_KEY to decrypt existing data." [
      (settings.security.SECRET_KEY or null)
    ])
  ];
  options.idr.forgejo =
    resources.options
    // {
      package = opt types.package top.self.packages.${system}.forgejo ''
        Forgejo 17 with credential-file support for authentication sources,
        updates that withdraw a source's removed 2FA bypass and SSH keys,
        and the manage_email feature restriction. With database replicas,
        the administrator API must honor X-Forgejo-Read-Primary for
        provisioning requests.
      '';
      settings = opt (types.attrsOf (types.attrsOf (types.oneOf [top.idr-lib.types.settingsSecret types.str types.int types.bool types.float]))) {} "Native app.ini sections, with DEFAULT for global keys and runtime secrets in place of values.";
      ingress.gateways = names "Envoy gateways serving the HTTPS root URL.";
      ssh.gateways = names "Envoy gateways with TCP listeners on server.SSH_PORT.";
      egress.gateway = opt (types.nullOr types.str) null "Envoy gateway whose forwardProxy grant handles HTTP and Git subprocesses.";
      egress.webhookGateway = opt (types.nullOr types.str) null "Envoy forward proxy for webhook delivery.";
      postgresqlClient = opt (types.nullOr types.str) null "Imported IDR PostgreSQL client used for the primary and optional read replicas.";
      ha =
        opt (types.nullOr (types.submodule {
          options = {
            client = mkOption {
              type = types.str;
              description = "Ceph client in services.storage.";
            };
            image = mkOption {
              type = types.str;
              description = "Shared pool/image to mount exclusively.";
            };
            user = mkOption {
              type = types.str;
              description = "Service account with stable UID and primary GID on every candidate.";
            };
          };
        }))
        null "Run as a mesh singleton with an exclusive RBD filesystem.";
    };
  config = lib.mkMerge [
    {
      assertions =
        resources.assertions
        ++ [
          {
            assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
            message = "Forgejo service ${unit} needs a private namespace. Set idr.mesh.id or use idr.network.join outside the mesh.";
          }
          {
            assertion = mesh.enable || (!shared && cfg.ingress.gateways == [] && cfg.ssh.gateways == [] && cfg.egress.gateway == null && cfg.egress.webhookGateway == null);
            message = "Forgejo HA and Envoy gateways need an enabled mesh ID on ${unit}.";
          }
          {
            assertion = settings.security.INSTALL_LOCK && settings.server.PROTOCOL or "http" == "http";
            message = "Forgejo needs its installation locked and a loopback HTTP endpoint for local administration. Terminate TLS at Envoy.";
          }
          {
            assertion = !shared || (db != null && db.replicas.enable);
            message = "Forgejo HA needs a PostgreSQL client with replicas enabled.";
          }
          {
            assertion = shared == mesh.singleton.enable;
            message = "Use idr.forgejo.ha for singleton storage.";
          }
          {
            assertion = (cfg.egress.gateway == null || proxy != null) && (cfg.egress.webhookGateway == null || webhookProxy != null);
            message = "Give each Forgejo egress gateway a forwardProxy destination policy.";
          }
          {
            assertion = cfg.ssh.gateways == [] || (hasSSH && !settings.server.DISABLE_SSH);
            message = "Enable the Forgejo SSH server for SSH gateways.";
          }
          {
            assertion = !hasSSH || settings.server.SSH_LISTEN_PORT != port;
            message = "Give Forgejo HTTP and SSH separate ports.";
          }
          {
            assertion = lib.all (e: !(lib.elem "${e.section}.${e.key}" native) || isSecret e.value) entries;
            message = "Use runtime secret references for Forgejo keys and passwords.";
          }
        ];
      idr.forgejo.settings = {
        DEFAULT.RUN_MODE = lib.mkDefault "prod";
        admin.EXTERNAL_USER_DISABLE_FEATURES = lib.mkIf (resources.plan.provider != null) (lib.mkDefault "manage_email");
        security.INSTALL_LOCK = true;
        server = {
          HTTP_ADDR = "::";
          HTTP_PORT = lib.mkDefault 3000;
          APP_DATA_PATH = lib.mkDefault "${state}/data";
          START_SSH_SERVER = lib.mkDefault false;
          SSH_LISTEN_HOST = lib.mkDefault "::";
          SSH_LISTEN_PORT = lib.mkDefault 2222;
          SSH_PORT = lib.mkDefault 22;
        };
        database =
          if db == null
          then {DB_TYPE = lib.mkDefault "sqlite3";}
          else
            {
              DB_TYPE = "postgres";
              NAME = db.database;
              USER = db.user;
              HOST_PRIMARY = "${db.host}:${db.environment.PGPORT}";
            }
            // lib.optionalAttrs db.replicas.enable {HOST_REPLICA = "${db.host}:${toString db.replicas.port}";};
        metrics.ENABLED = lib.mkDefault true;
        log.MODE = lib.mkDefault "console";
        proxy = lib.mkIf (proxy != null) {
          PROXY_ENABLED = true;
          # Migrations may only dial a proxy named here. Without PROXY_HOSTS
          # the environment still decides which requests use it, so loopback
          # and the NO_PROXY list stay direct.
          PROXY_URL = lib.mkDefault proxy;
        };
        # A grant of every public host keeps Forgejo's default list, which
        # means the same and also covers the hosts that bypass the proxy.
        migrations = lib.mkIf (proxy != null) {ALLOWED_DOMAINS = allowed grant;};
        webhook = lib.mkIf (webhookProxy != null) {
          PROXY_URL = webhookProxy;
          PROXY_HOSTS = lib.mkDefault "**";
          ALLOWED_HOST_LIST = allowed webhookGrant;
        };
      };
      idr.secrets-used = loaded;
      idr.secrets-restarts = map (s: s.restartTarget) loaded;
      idr.mesh = lib.mkIf mesh.enable {
        declarations.forgejo = {
          file = plan;
          secrets = loaded;
        };
        healthChecks.ready.http = {
          inherit port;
          path = "/api/healthz";
        };
      };
      idr.telemetry.metrics = {
        forgejo = lib.mkIf settings.metrics.ENABLED {
          format = "prometheus";
          tcp = {inherit port;};
        };
        provision = {
          format = "prometheus";
          file = "${runtime}/apply.prom";
        };
      };
      # Machines share the group by source name, so the rules do not depend on
      # this machine's settings. The status is written once per application:
      # its age says nothing.
      idr.telemetry.alerts = lib.mkIf config.idr.telemetry.collecting {
        idr-forgejo.rules = let
          source = builtins.toJSON unit;
          highest = series: "max by (machine, source) (${series})";
          failing = highest ''idr_forgejo_apply_failing{source=${source},endpoint="files"}'';
          answering = highest ''up{source=${source},endpoint="forgejo"}'';
          collected = highest ''up{source=${source},endpoint="files"}'';
          active = highest ''idr_mesh_workload_active{source="idr-mesh",workload=${source}}'';
          server = "Forgejo {{ $labels.source }} on {{ $labels.machine }}";
        in
          lib.mapAttrsRecursive (_: lib.mkDefault) {
            IdrForgejoProvisioningFailing = {
              # A standby's last sample can outlive its unit.
              expr = "${failing} == 1 unless on (machine) ${active} == 0";
              for = "10m";
              annotations.summary = "${server} keeps failing to apply its declarations or has not finished. Check its journal.";
            };
            IdrForgejoProvisioningStatusMissing = {
              # The mesh also reports workloads whose own metrics go to another
              # tenant. The target "files" shows that they arrive here, even
              # while its scrapes fail, but it exists without Forgejo running.
              expr = ''
                (
                  ${answering} == 1
                  or
                  ${collected} and on (machine) ${active} == 1
                )
                unless ${failing}
                unless on (machine) ${active} == 0
              '';
              for = "5m";
              annotations.summary = "${server} runs but does not report whether its declarations are applied. Check its journal and that of idr-telemetry-files.";
            };
          };
      };
      process.argv = [start];
      systemd.service = {
        description = "Forgejo ${unit}";
        environment =
          {
            HOME = state;
            FORGEJO_WORK_DIR = state;
          }
          // lib.optionalAttrs (proxy != null) {
            HTTP_PROXY = proxy;
            HTTPS_PROXY = proxy;
            http_proxy = proxy;
            https_proxy = proxy;
            NO_PROXY = lib.mkDefault noProxy;
            no_proxy = lib.mkDefault noProxy;
          };
        serviceConfig =
          {
            Type = "exec";
            DynamicUser = !shared;
            User =
              if shared
              then cfg.ha.user
              else instance;
            RuntimeDirectory = instance;
            RuntimeDirectoryMode = "0700";
            UMask = "0077";
            PrivateTmp = true;
            Restart = "always";
            RestartSec = 3;
            LoadCredential = map (s: "${keyOf s}:${toString s.path}") loaded;
          }
          // lib.optionalAttrs (!shared) {
            # DynamicUser mounts state noexec. Without an executable hooks
            # directory Git accepts pushes but silently skips Forgejo's checks.
            ExecStartPre = lib.mkAfter [("${pkgs.coreutils}/bin/mkdir -p " + lib.escapeShellArg hooks)];
            ExecPaths = ["-${hooks}"];
            StateDirectory = instance;
            StateDirectoryMode = "0700";
          };
      };
    }
    (lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = lib.mkIf (!shared) "/var/lib/private/${instance}";})
    (lib.mkIf shared {
      idr.mesh.singleton = {
        enable = true;
        units = [storage attach];
        # The same readiness window covers RBD lock recovery, migration
        # and the first successful HTTP probes after a crash.
        healthTimeoutSeconds = lib.mkDefault 120;
      };
      services.storage = {
        imports = [top.self.modules.service.mesh];
        idr.ceph-client.${cfg.ha.client}.rbd.maps.${cfg.ha.image}.mount = {
          path = mount;
          # An exclusive lock transfers the image but cannot transfer the
          # old host's dirty pages, including an acknowledged branch update.
          options = ["sync"];
        };
      };
      systemd.service = {
        wants = ["${storage}.service"];
        after = ["${storage}.service" "${attach}.service"];
        partOf = ["${attach}.service"];
        serviceConfig.ReadWritePaths = [mount];
        serviceConfig.ExecStartPre = [
          "${pkgs.util-linux}/bin/mountpoint -q ${mount}"
          "+${pkgs.coreutils}/bin/install -d -m 0700 -o ${cfg.ha.user} ${state}"
        ];
      };
    })
  ];
}
