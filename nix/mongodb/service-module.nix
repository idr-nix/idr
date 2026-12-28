top: {
  lib,
  config,
  systemdPackage,
  ...
}: let
  inherit (lib) types mkOption;
  system = systemdPackage.stdenv.hostPlatform.system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  cfg = config.idr.mongodb;
  mesh = config.idr.mesh;
  id =
    if mesh.enable
    then mesh.id
    else null;
  namespace = config.idr.network.namespace;
  peers = lib.filter (c: c.meshId != null && c.psk != null) (lib.attrValues cfg.clients);
  unit = config.systemd.unitName;
  dir = "mongodb/${unit}";
  runtime = "/run/${dir}";
  user = "mongo-${builtins.substring 0 16 (builtins.hashString "sha256" unit)}";
  secret = top.idr-lib.types.secret;
  json =
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    }).json;
  option = type: default: description: mkOption {inherit type default description;};
  router = cfg.settings ? sharding.configDB;
  replicated = cfg.settings ? replication.replSetName;
  replicaSet = cfg.settings.replication.replSetName or null;
  port = cfg.settings.net.port;
  tls = lib.elem (cfg.settings.net.tls.mode or "disabled") ["preferTLS" "requireTLS"];
  # The settings with which this member joins. A generated name is not known here.
  own = lib.optionalAttrs (lib.isString mesh.instanceName) (cfg.memberSettings.${mesh.instanceName} or {});
  arbiter = own.arbiterOnly or false;
  electable = !arbiter && own.priority or 1 != 0;
  settings = top.idr-lib.secretSettings {
    inherit pkgs;
    name = unit;
    settings = lib.recursiveUpdate cfg.settings (lib.optionalAttrs (!router) {
      storage.dbPath = "/var/lib/${dir}";
      security.authorization = "enabled";
    });
  };
  # MongoDB accepts at most two member keys and retries with the second.
  # [current, next] and its successor have one key in common in both directions.
  managedKeys = lib.length cfg.memberKeys == 1 && top.idr-lib.rotatingPassword (lib.head cfg.memberKeys);
  keys = top.idr-lib.secretSettings {
    inherit pkgs;
    name = "${unit}-keys";
    settings =
      if managedKeys
      then lib.take 2 (top.idr-lib.passwordOverlap (lib.head cfg.memberKeys))
      else cfg.memberKeys;
  };
  rotating = c: c.rotation != null;
  login = c: top.idr-lib.rotatingLogin c.rotation c.password;
  users =
    cfg.users
    // lib.concatMapAttrs (_: c: let
      active = login c;
    in
      lib.mapAttrs (name: password:
        {
          inherit password;
          inherit (c) roles;
        }
        // lib.optionalAttrs (rotating c && name == active.previousUser) {
          inherit (active) expires generation nextUser;
          currentUser = active.user;
        })
      c.passwords)
    cfg.clients;
  # Expiring a previousOf file must not republish the local declaration.
  # Its public generation and deadline fence the previous login on every host.
  previousPaths = map (c: (login c).previous.path) (lib.filter rotating (lib.attrValues cfg.clients));
  plan = top.idr-lib.secretSettings {
    inherit pkgs;
    name = "${unit}-apply";
    settings = {
      inherit id port users replicaSet router;
      inherit (cfg) adminPassword previousAdminPassword initialMembers replicaConfig memberSettings sharding;
      pbm = cfg.backup.password != null;
      configServer = (cfg.settings.sharding.clusterRole or "") == "configsvr";
    };
  };
  shell = lib.getExe' pkgs.mongosh "mongosh";
  local = "mongodb://127.0.0.1:${toString port}/admin?directConnection=true&serverSelectionTimeoutMS=2000";
  restartCheck = pkgs.writers.writeNu "mongodb-restart" ''
    def main [] {
      let pid = ^${lib.getExe' systemdPackage "systemctl"} show --property=MainPID --value ${unit}.service | str trim
      with-env {IDR_MONGO_PLAN: "${runtime}-apply/plan.json", IDR_MONGO_LOGIN: "${./login.js}"} {
        exec ${lib.getExe' pkgs.util-linux "nsenter"} --target $pid --mount --net -- ${shell} --norc --quiet "${local}" --file ${./restart.js}
      }
    }
  '';
  prepareKeys = pkgs.writers.writeNu "mongodb-keyfile" ''
    def main [path: path] {
      let keys = open --raw $path | from json
      $keys | to yaml | save --force $path
    }
  '';
  # mongos prints its settings on success. They can hold secrets.
  validateRouter = pkgs.writers.writeNu "mongodb-router-validate" ''
    def main [config: path] {
      let result = ^${lib.getExe' cfg.package "mongos"} --config $config --outputConfig | complete
      if $result.exit_code != 0 {
        error make {msg: "mongos rejected the rendered settings"}
      }
    }
  '';
  startRouter =
    pkgs.writers.writeNu "mongodb-router" {
      makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.getent])];
    } (builtins.readFile ../mesh/await-peer.nu
      + ''
        def main [config: path] {
          # mongos cannot start before it can read the config server replica set.
          # Only a seed list entirely in one mesh service has a common readiness view.
          let catalog = (open $config).sharding.configDB | split row "/"
          if ($catalog | length) == 2 {
            let seeds = $catalog.1 | split row ","
            let hosts = $seeds | parse --regex '^(?:[a-zA-Z0-9_-]+[.])?(?<id>[0-9a-f]{12})[.]mesh(?::[0-9]+)?$'
            if ($hosts | length) == ($seeds | length) and ($hosts.id | uniq | length) == 1 {
              await-peer $hosts.0.id
            }
          }
          exec ${lib.getExe' cfg.package "mongos"} --config $config
        }
      '');
  # A router listens only once it has reached the catalog.
  apply = pkgs.writers.writeNu "mongodb-apply" ''
    def main [] {
      while (^${lib.getExe' pkgs.netcat-openbsd "nc"} -z 127.0.0.1 ${toString port} | complete).exit_code != 0 { sleep 1sec }
      let args = [--quiet --norc "${local}" --file "${./apply.js}"]
      if ($env.IDR_MONGO_CHECK? | is-empty) {
        loop {
          ^${shell} ...$args
          sleep 5min
        }
      }
      exec ${shell} ...$args
    }
  '';
  common = {
    DynamicUser = true;
    # mongosh uses V8 in the startup and readiness probes and in the apply unit.
    MemoryDenyWriteExecute = false;
    User = user;
    RuntimeDirectoryMode = "0700";
    UMask = "0077";
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "MongoDB on ${unit} needs overlapping member keys and the preceding administrator password during rotation."
      ([cfg.adminPassword] ++ lib.optionals (!managedKeys) cfg.memberKeys))
    (top.idr-lib.blockSecretRotation "MongoDB on ${unit} needs overlapping logins. Enable client rotation or coordinate the password change."
      (lib.mapAttrsToList (_: user: user.password) cfg.users
        ++ lib.concatMap (c: lib.optionals (!rotating c) (lib.attrValues c.passwords)) (lib.attrValues cfg.clients)))
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    (lib.modules.importApply ./gateways.nix top)
    (lib.modules.importApply ./operations.nix {inherit top arbiter;})
    (lib.modules.importApply ./client-options.nix top)
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = lib.mkIf (!router) "/var/lib/private/${dir}";};})
  ];
  options.idr.mongodb = {
    package = mkOption {
      type = types.package;
      default =
        (import top.inputs.nixpkgs {
          inherit system;
          config.allowUnfreePredicate = p: lib.getName p == "mongodb-ce";
        }).mongodb-ce;
      defaultText = lib.literalExpression "pkgs.mongodb-ce";
      description = "MongoDB server and router package. The default uses the SSPL Community Edition.";
    };
    settings = option (types.attrsOf json) {} "Upstream mongod or mongos configuration with runtime secrets. Set sharding.configDB for a router.";
    initialMembers = option (types.ints.between 1 50) 3 "Number of named members required at initial replica set formation.";
    memberSettings = option (types.attrsOf (types.attrsOf json)) {} "Replica set member configuration by persistent mesh name, applied on admission. MongoDB assigns the numeric ID and IDR supplies the host.";
    previousAdminPassword = option (types.nullOr secret) null "Previous provisioning password during administrator credential rotation.";
    replicaConfig = option (types.attrsOf json) {} "Additional replica set initiation options, including settings.";
    memberKeys = option (types.listOf secret) [] "Internal authentication keys in send order, shared by every component. For a single rotating generated key, IDR also supplies its prepared successor.";
    adminPassword = mkOption {
      type = secret;
      description = "Initial password for the local provisioning account idr in admin.";
    };
    sharding = option (types.attrsOf json) {} "Router declarations for shards, databases, collections and zone ranges.";
    users = option (types.attrsOf (types.submodule {
      options = {
        password = mkOption {
          type = secret;
          description = "SCRAM password.";
        };
        roles = option (types.listOf json) [] "MongoDB roles on the admin user.";
      };
    })) {} "Additional database logins by name.";
    clients = option (types.attrsOf (types.submodule ({
      name,
      config,
      ...
    }: {
      options = {
        meshId = option (types.nullOr (types.strMatching "[a-f0-9]{12}")) null "Application mesh ID. Omit it and psk for an application in the same network namespace.";
        psk = option (types.nullOr secret) null "WireGuard PSK for the application.";
        database = option types.str name "Application database.";
        password = mkOption {
          type = secret;
          description = "Password of the default login.";
        };
        otherPasswords = option (types.attrsOf secret) {} "Additional logins with the same roles for overlapping rotation.";
        rotation = top.idr-lib.loginRotationOption;
        activeUser = mkOption {
          type = types.str;
          default =
            if rotating config
            then (login config).user
            else name;
          defaultText = lib.literalMD "The active login of `rotation`, or the client name.";
          readOnly = rotating config;
          description = "Login supplied to the application. With rotation, IDR selects it at promotion.";
        };
        passwords = mkOption {
          type = types.attrsOf secret;
          internal = true;
          description = "All logins for this client.";
        };
        roles = option (types.listOf json) [] "MongoDB role names or role and database documents.";
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = "Import into the application to receive MongoDB connection settings and, with meshId and psk, mesh access.";
        };
      };
      config = {
        passwords =
          if rotating config
          then (login config).passwords
          else {${name} = config.password;} // config.otherPasswords;
        module = lib.modules.importApply ./client.nix {
          inherit top name id namespace unit replicaSet port tls;
          client = config;
          peer = mesh.peers.${config.meshId}.module or (throw "Enable the mesh on ${unit} and set idr.mongodb.clients.${name}.psk for this mesh client.");
        };
      };
    }))) {} "Applications allowed to connect.";
  };
  config = {
    assertions = [
      {
        assertion = mesh.enable || !lib.elem namespace ["root" "physical"];
        message = "MongoDB ${unit} needs a private network namespace for local administrator setup. Set idr.mesh.id or idr.network.join.";
      }
      {
        assertion = mesh.enable || (!replicated && !router && cfg.gateways == {});
        message = "MongoDB ${unit} needs the mesh for replica set membership, router coordination and team gateways.";
      }
      {
        assertion = lib.all (c: (c.meshId == null) == (c.psk == null)) (lib.attrValues cfg.clients);
        message = "Set meshId and psk together for MongoDB clients of ${unit}.";
      }
      {
        assertion = mesh.enable || peers == [];
        message = "Enable the mesh on MongoDB ${unit} to grant mesh clients access.";
      }
      {
        assertion = lib.all (member: !(member ? _id || member ? host)) (lib.attrValues cfg.memberSettings);
        message = "MongoDB memberSettings uses persistent mesh names. Leave the numeric ID and host to the replica set.";
      }
      {
        assertion = lib.all (db:
          lib.all (collection: let
            fields = collection.shardKey or [];
          in
            lib.isList fields
            && fields != []
            && lib.all (field: lib.isAttrs field && lib.length (lib.attrNames field) == 1) fields
            && lib.allUnique (lib.concatMap lib.attrNames fields)
            && !(collection ? options.shardCollection || collection ? options.key))
          (lib.attrValues (db.collections or {}))) (lib.attrValues (cfg.sharding.databases or {}));
        message = "Give each sharded collection an ordered shardKey of distinct single-field documents. Supply only additional shardCollection options in options.";
      }
      {
        assertion = router || cfg.sharding == {};
        message = "Declare sharding on a MongoDB router with settings.sharding.configDB.";
      }
      {
        assertion = !replicated || cfg.memberKeys != [];
        message = "MongoDB replica sets need memberKeys.";
      }
      {
        assertion = !router || (!replicated && cfg.memberKeys != []);
        message = "MongoDB routers require memberKeys and no replication.replSetName.";
      }
      {
        assertion = lib.all (c: !rotating c || c.otherPasswords == {}) (lib.attrValues cfg.clients);
        message = "MongoDB client rotation manages all three logins. Omit otherPasswords.";
      }
      {
        assertion = lib.all (name: !(cfg.clients.${name}.otherPasswords ? ${name})) (lib.attrNames cfg.clients);
        message = "MongoDB otherPasswords must not replace the principal login.";
      }
      {
        assertion = lib.allUnique (["idr"] ++ lib.attrNames cfg.users ++ lib.concatMap (c: lib.attrNames c.passwords) (lib.attrValues cfg.clients));
        message = "MongoDB logins must be distinct.";
      }
      {
        assertion = lib.all (c: c.passwords ? ${c.activeUser}) (lib.attrValues cfg.clients);
        message = "MongoDB activeUser must be a declared login.";
      }
    ];
    idr.mongodb.settings = lib.mkMerge [
      {
        net = {
          port = lib.mkDefault 27017;
          bindIpAll = lib.mkIf mesh.enable (lib.mkDefault true);
          ipv6 = true;
        };
      }
      (lib.mkIf (cfg.memberKeys != []) {security.keyFile = "${runtime}/keys";})
    ];
    idr.secrets-used = settings.secrets ++ keys.secrets ++ plan.secrets;
    idr.secrets-restarts = settings.restartTargets ++ keys.restartTargets;
    idr.secrets-restarts-units.apply = plan.restartTargets;
    idr.network.units = lib.optional (!mesh.enable) "apply";
    idr.mesh = lib.mkIf mesh.enable {
      instanceName = lib.mkDefault {generate = true;};
      # MongoDB refuses to initiate a set on a member that cannot be elected.
      initialInstance = lib.mkIf (replicated && electable) "mongodb-founder";
      units = ["apply"];
      rolling.enable = lib.mkDefault (replicated || router);
      rolling.restartCheck = lib.mkIf replicated (lib.mkDefault ["${restartCheck}"]);
      # A replica answers hello once it has recovered its local storage.
      startupCheck = lib.mkIf replicated [shell "--norc" "--quiet" local "--eval" "quit(db.hello().ok ? 0 : 1)"];
      healthChecks.mongodb.timeoutSeconds = 15;
      healthChecks.mongodb.exec = [
        shell
        "--norc"
        "--quiet"
        local
        "--eval"
        "const h = db.hello(); quit(${
          if arbiter
          then "h.arbiterOnly"
          else "h.isWritablePrimary || h.secondary"
        } ? 0 : 1)"
      ];
      declarations.mongodb = {
        file = plan.placeholders;
        lease = lib.mkIf router "mongodb-apply";
        secrets = lib.filter (s: !lib.elem s.path previousPaths) plan.secrets;
      };
      peers = lib.mkMerge ([
          (lib.mkIf replicated {
            ${id}.inbound.mongodb = {
              proto = "tcp";
              inherit port;
            };
          })
        ]
        ++ map (c: {
          ${c.meshId} = {
            inherit (c) psk;
            inbound.mongodb = {
              proto = "tcp";
              inherit port;
            };
          };
        })
        peers);
    };
    process.argv =
      if router
      then ["${startRouter}" "${runtime}/config.json"]
      else [(lib.getExe' cfg.package "mongod") "--config" "${runtime}/config.json"];
    systemd.service = {
      description = "MongoDB ${unit}";
      environment.HOME = runtime;
      serviceConfig =
        common
        // {
          # MongoDB locks credential memory and uses getifaddrs during startup.
          SystemCallFilter = lib.remove "~@memlock" config.idr.preset.systemCallFilter;
          RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
          RuntimeDirectory = [dir];
          StateDirectory = lib.optional (!router) dir;
          StateDirectoryMode = "0700";
          LoadCredential = lib.unique (settings.credentials ++ keys.credentials);
          ExecStartPre =
            [(settings.render "${runtime}/config.json")]
            ++ lib.optionals (cfg.memberKeys != []) [
              (keys.render "${runtime}/keys")
              "${prepareKeys} ${runtime}/keys"
            ]
            ++ lib.optional router "${validateRouter} ${runtime}/config.json";
          TimeoutStopSec = "120s";
          # A member recovers its storage before it answers.
          TimeoutStartSec = lib.mkIf replicated (lib.mkDefault "15min");
        };
    };
    systemd.services.apply = {
      description = "Reconcile MongoDB ${unit}";
      wantedBy = lib.optional (!mesh.enable) "${unit}.service";
      after = lib.optional (!mesh.enable) "${unit}.service";
      partOf = lib.optional (!mesh.enable) "${unit}.service";
      environment = {
        HOME = "${runtime}-apply";
        IDR_MONGO_PLAN = "${runtime}-apply/plan.json";
        IDR_MONGO_CHECK = lib.mkIf mesh.enable (builtins.toJSON mesh.declarations.mongodb.check);
      };
      serviceConfig =
        common
        // {
          RuntimeDirectory = "${dir}-apply";
          RuntimeDirectoryPreserve = "restart";
          LoadCredential = plan.credentials;
          ExecStartPre = plan.render "${runtime}-apply/plan.json";
          ExecStart = "${apply}";
          Restart = "always";
          RestartSec = 10;
        };
    };
  };
}
