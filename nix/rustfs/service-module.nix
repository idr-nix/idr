# RustFS takes a pool as one argument that numbers its members, and all the
# pools at its start. So each member has a place, `p<pool>n<number>`, in the
# mesh's shared value `rustfs-pools`, which gives the mesh the labels to
# resolve: nix/rustfs/programs places the members, starts them with the
# pools of the moment and has a running cluster take up a pool that joins.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkOption types;
  inherit (top.idr-lib) hardening isSecret;
  cfg = config.idr.rustfs;
  mesh = config.idr.mesh;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  unit = config.systemd.unitName or (baseNameOf (dirOf config.configData."rustfs.json".path));
  instance =
    if builtins.match "[A-Za-z0-9_-]{1,25}" unit != null
    then unit
    else "rustfs-${builtins.substring 0 16 (builtins.hashString "sha256" unit)}";
  runtime = "/run/${instance}";
  # The drives under the same paths in every member, whatever its unit's name:
  # a pool's argument gives one path for all of them. A unit's own temporary
  # filesystem holds links to its state directories, which systemd mounts
  # with the dynamic user's IDs where the unit sees them alone.
  drivesDirectory = "/run/idr-rustfs";
  numbers = map toString (lib.range 1 cfg.drives);
  poolDrives =
    cfg.drives
    * (
      if clustered
      then cfg.cluster.members
      else 1
    );
  setSizes = lib.filter (size: lib.mod poolDrives size == 0) (lib.range 2 16);
  setSize = let
    value = settings.RUSTFS_ERASURE_SET_DRIVE_COUNT or 0;
    digits = lib.removePrefix "+" (render value);
  in
    if isSecret value || builtins.match "[0-9]+" digits == null
    then null
    else lib.toIntBase10 digits;
  stateOf = number: "/var/lib/private/${instance}-${number}";
  driveName = number:
    if number == "1"
    then "default"
    else "drive${number}";

  clustered = mesh.enable && cfg.cluster.members != null;
  local = !mesh.enable;
  storage = config.idr.dataDirs.default.path or null;
  localState =
    if storage != null
    then storage
    else "/var/lib/${instance}-control";
  label =
    if local
    then "local-${instance}"
    else mesh.id;
  peers = lib.filterAttrs (_: client: client.meshId != null && client.psk != null) cfg.clients;
  gateways =
    if local
    then {}
    else cfg.gateways;
  pools = "rustfs-pools";
  # The declared state of the cluster, which the members apply one at a
  # time, by the lease of the same declaration.
  access = "rustfs-access";
  accessCheck = mesh.declarations.${access}.check;
  loadedAccess = "/run/${instance}-control/loaded.json";
  lease = "rustfs-control";
  # What the members created of it.
  applied = "rustfs-applied";
  controlMetrics = "/run/${instance}-control/control.prom";
  idr-rustfs = lib.getExe top.self.packages.${system}.idr-rustfs;
  declarationPath = config.configData."rustfs.json".path;

  settings = lib.filterAttrs (_: value: value != null) cfg.settings;
  owned = [
    "RUSTFS_VOLUMES"
    "RUSTFS_ADDRESS"
    "RUSTFS_ACCESS_KEY"
    "RUSTFS_ACCESS_KEY_FILE"
    "RUSTFS_SECRET_KEY"
    "RUSTFS_SECRET_KEY_FILE"
    "RUSTFS_RPC_SECRET"
    "RUSTFS_LOCAL_ENDPOINT_HOST"
    "RUSTFS_STARTUP_TOPOLOGY_WAIT_MODE"
    "RUSTFS_CONFIG_FILE"
    "RUSTFS_CONSOLE_ENABLE"
    "RUSTFS_CONSOLE_ADDRESS"
    # The members, the mesh and the gateways ask each member's health over
    # plain HTTP, with the drives that it reaches.
    "RUSTFS_TLS_PATH"
    "RUSTFS_HEALTH_ENDPOINT_ENABLE"
    "RUSTFS_HEALTH_MINIMAL_RESPONSE_ENABLE"
  ];
  ownedSet = lib.filter (key: settings ? ${key}) owned;
  # systemd expands percent signs in a unit's environment.
  render = value:
    if lib.isBool value
    then lib.boolToString value
    else lib.replaceStrings ["%"] ["%%"] (toString value);
  settingSecrets = lib.filterAttrs (_: isSecret) settings;
  # A variable that names a file takes the credential's path, another its
  # content, which the start reads into the environment. RustFS's names for
  # a file end so, before the ID of a target that has one.
  credentialOf = key: "setting-${key}";
  fileNames = ["FILE" "JWT_PATH" "CLIENT_KEY" "CLIENT_CERT" "CLIENT_CA" "TLS_CA" "CA_CERT"];
  byFile = lib.filterAttrs (key: _: builtins.match ".*_(${lib.concatStringsSep "|" fileNames})(_[A-Za-z0-9_]+)?" key != null) settingSecrets;
  byValue = removeAttrs settingSecrets (lib.attrNames byFile);

  declaration = {
    version = 1;
    inherit unit drivesDirectory runtime;
    server = lib.getExe cfg.package;
    meshId = label;
    inherit (cfg) port drives;
    hostDrives = map stateOf numbers;
    stateDirectories = map (number: "/var/lib/${instance}-${number}") numbers;
    secretFiles = {RUSTFS_SECRET_KEY_FILE = "secret-key";} // lib.mapAttrs (key: _: credentialOf key) byFile;
    secretEnvironment = lib.optionalAttrs clustered {RUSTFS_RPC_SECRET = "rpc-secret";} // lib.mapAttrs (key: _: credentialOf key) byValue;
    cluster =
      if clustered
      then {
        inherit (cfg.cluster) members rebalance;
        registry = "/run/idr-mesh/shared/${mesh.id}/${pools}.json";
      }
      else null;
    control = {
      directory =
        if local
        then localState
        else mesh.sharedDirectory;
      lease =
        if local
        then null
        else "/run/idr-mesh/leases/${lease}.json";
      check = lib.optionals mesh.enable (lib.init accessCheck ++ [loadedAccess]);
      metrics = controlMetrics;
      inherit (cfg) accessKey;
      inherit region;
      access = accessDeclaration;
      keys = "access-keys";
    };
  };
  json = (pkgs.formats.json {}).type;
  # RustFS takes several regions and signs for the first.
  region = lib.head (lib.splitString "," (toString (settings.RUSTFS_REGION or "us-east-1")));
  # A bucket's configurations that S3 takes as XML, by subresource, each
  # with its root element.
  configurations = {
    lifecycle = "LifecycleConfiguration";
    cors = "CORSConfiguration";
    encryption = "ServerSideEncryptionConfiguration";
    tagging = "Tagging";
    notification = "NotificationConfiguration";
    replication = "ReplicationConfiguration";
    object-lock = "ObjectLockConfiguration";
    publicAccessBlock = "PublicAccessBlockConfiguration";
  };
  invalidBuckets = lib.filter (name:
    builtins.match "[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]" name
    == null
    || name == "rustfs"
    || builtins.match "([0-9]+[.]){3}[0-9]+" name != null
    || lib.any (part: lib.hasInfix part name) [".." ".-" "-."]) (lib.attrNames cfg.buckets);
  suspended = lib.attrNames (lib.filterAttrs (_: bucket:
    bucket.versioning == false && (bucket.objectLock || bucket.configuration ? object-lock || bucket.configuration ? replication))
  cfg.buckets);
  # An access key as RustFS takes one.
  accessKeyPattern = "[^=,]{3,128}";
  # Each of a client's keys is a user with the client's policies.
  clientPolicy = name: "client-${name}";
  rotations = lib.mapAttrs (name: client: let
    owner = lib.head client.rotation.names;
  in
    assert lib.assertMsg (client.activeKey == null && lib.attrNames client.keys == [owner]) "RustFS client ${name} with rotation needs only keys.${owner}, the first reserved access key, and no activeKey.";
      top.idr-lib.rotatingLogin client.rotation client.keys.${owner})
  (lib.filterAttrs (_: client: client.rotation != null) cfg.clients);
  clientKeys = lib.mapAttrs (name: client: rotations.${name}.passwords or client.keys) cfg.clients;
  activeKey = name: client:
    if rotations ? ${name}
    then rotations.${name}.user
    else if client.activeKey != null
    then client.activeKey
    else lib.head (lib.attrNames client.keys);
  clientUsers = lib.concatMapAttrs (name: client:
    lib.mapAttrs (_: secretKey: {
      inherit secretKey;
      policies = lib.optional (client.policy != null) (clientPolicy name) ++ client.policies;
    })
    clientKeys.${name})
  cfg.clients;
  users = cfg.users // clientUsers;
  invalidKeys = lib.filter (key: key == cfg.accessKey || builtins.match accessKeyPattern key == null || builtins.match "[^[:space:]/\\]+" key == null) (lib.attrNames users);
  clientPolicies = lib.concatMapAttrs (name: client: lib.optionalAttrs (client.policy != null) {${clientPolicy name} = client.policy;}) cfg.clients;
  policies = cfg.policies // clientPolicies;
  duplicatePolicies = lib.attrNames (builtins.intersectAttrs cfg.policies clientPolicies);
  shared = lib.intersectLists (lib.attrNames cfg.users) (lib.attrNames clientUsers) ++ lib.filter (key: lib.length (lib.filter (keys: keys ? ${key}) (lib.attrValues clientKeys)) > 1) (lib.attrNames clientUsers);
  builtin = ["readwrite" "readonly" "writeonly" "diagnostics" "consoleAdmin" "KMSKeyAdministrator" "KMSKeyUser" "KMSAuditor"];
  attached = lib.concatMap (user: user.policies) (lib.attrValues users);
  # RustFS normalizes the path of a stored policy and splits an assignment
  # on commas. Both can make a name refer to another policy.
  invalidPolicies = lib.filter (name:
    builtins.match "[^[:space:]]+" name
    == null
    || lib.any (part: lib.elem part ["" "." ".."]) (lib.splitString "/" name)
    || (lib.hasInfix "," name && lib.elem name attached)) (lib.attrNames policies);
  unknownPolicies = lib.unique (lib.filter (name: !(policies ? ${name}) && !lib.elem name builtin) attached);
  # A secret key's input to the generator, by its access key.
  inputOf = key: "K_${builtins.substring 0 16 (builtins.hashString "sha256" key)}";
  # At expiry previousOf changes locally. Keep its bytes out of the
  # mesh declaration shared by members with independent clocks.
  retiring = lib.mapAttrs' (_: login:
    lib.nameValuePair login.previousUser {
      inherit (login) user nextUser expires;
      credential = inputOf login.previousUser;
    })
  rotations;
  issued = removeAttrs users (lib.attrNames retiring);
  userKeys = config.idr.secrets.access-keys;
  previousKey = config.idr.secrets.previous-secret-key;
  accessDeclaration = pkgs.writeText "${instance}-access.json" (builtins.toJSON ({
      version = 1;
      buckets = lib.mapAttrs (_: bucket: lib.filterAttrs (_: value: value != null) {inherit (bucket) objectLock versioning quota policy configuration;}) cfg.buckets;
      inherit policies configurations;
      users = lib.mapAttrs (_: user: {inherit (user) policies;}) users;
    }
    // lib.optionalAttrs (retiring != {}) {inherit retiring;}));
  secrets = [cfg.secretKey] ++ lib.optional clustered cfg.cluster.rpcSecret ++ lib.attrValues settingSecrets;
  s3Cluster = "${mesh.id}-s3";
  consoleCluster = "${mesh.id}-console";
  # Paths of the members' own interfaces on the ports of S3 and the console:
  # by whole segments, as a bucket can be called `profiles`, and those that
  # RustFS takes from a bucket `health` or `profile` alone.
  internal = map (path: {path_separated_prefix = path;}) ["/rustfs/rpc" "/rustfs/peer" "/minio/health"] ++ map (path: {inherit path;}) ["/health" "/health/live" "/health/ready" "/profile/cpu" "/profile/memory"];
  administration = map (path: {path_separated_prefix = path;}) ["/rustfs/admin" "/minio/admin"];
  refuse = match: {
    inherit match;
    direct_response.status = 404;
  };
  # The members' gRPC services, which no bucket's name matches.
  refuseServices = refuse {prefix = "/node_service.";};
  # Also on a port that the client names.
  withPorts = lib.concatMap (domain: [domain "${domain}:*"]);
  # A request for a host that is not served on the connection: a browser
  # that used one connection for two hosts asks again on another.
  misdirected = name: domains: {
    inherit name domains;
    routes = [
      {
        match.prefix = "/";
        direct_response.status = 421;
      }
    ];
  };
  # RustFS takes the client's address and HTTPS from the gateways alone,
  # which say both themselves, for policies that name them.
  forwarded = {
    request_headers_to_remove = ["forwarded" "x-forwarded-host" "x-real-ip"];
    request_headers_to_add =
      lib.mapAttrsToList (key: value: {
        header = {inherit key value;};
        append_action = "OVERWRITE_IF_EXISTS_OR_ADD";
      }) {
        x-forwarded-for = "%DOWNSTREAM_DIRECT_REMOTE_ADDRESS_WITHOUT_PORT%";
        x-forwarded-proto = "https";
      };
  };
  # Transfers can exceed Envoy's ordinary route timeout.
  forward = cluster: {
    match.prefix = "/";
    route = {
      inherit cluster;
      timeout = "0s";
    };
  };
  collecting = config.idr.telemetry.collecting or false;
  own = "rustfs_cluster=${builtins.toJSON label}";
  members = "rustfs_cluster" + lib.optionalString local ", machine";
  alerts = {
    IdrRustfsWriteQuorumLost = {
      expr = "min by (${members}) (idr_rustfs_write_quorum{${own}}) == 0";
      for = "2m";
      annotations.summary = "A member of RustFS {{ $labels.rustfs_cluster }} cannot write to every set of drives: too many members or drives of a set are gone.";
    };
    IdrRustfsDrivesUnavailable = {
      expr = "max by (${members}) (idr_rustfs_unavailable_drives{${own}}) > 0";
      for = "15m";
      annotations.summary = "Members of RustFS {{ $labels.rustfs_cluster }} have not reached {{ $value }} of its drives for 15 minutes: a member is down, or a drive failed.";
    };
    IdrRustfsMemberNotServing = {
      expr = "min by (rustfs_cluster, source, machine) (idr_rustfs_ready{${own}}) == 0";
      for = "10m";
      annotations.summary = "The member {{ $labels.source }} on {{ $labels.machine }} of RustFS {{ $labels.rustfs_cluster }} has not served for 10 minutes.";
    };
    # New objects go to the pools with room.
    IdrRustfsPoolsFilling = {
      expr = "min by (${members}) (max by (${members}, pool) (idr_rustfs_pool_used_ratio{${own}})) > 0.85";
      for = "30m";
      annotations.summary = "Every pool of RustFS {{ $labels.rustfs_cluster }} is more than 85% full: start the members of another pool.";
    };
    IdrRustfsMembersWaiting = {
      expr = "max by (rustfs_cluster) (idr_rustfs_waiting_members{${own}}) > 0";
      for = "30m";
      annotations.summary = "Instances of RustFS {{ $labels.rustfs_cluster }} have waited for a place for 30 minutes: a pool takes as many members as cluster.members, on machines of their own.";
    };
    IdrRustfsPoolNotServing = {
      expr = "max by (rustfs_cluster) (idr_rustfs_pools{${own},state=\"joining\"}) > 0";
      for = "30m";
      annotations.summary = "A pool of RustFS {{ $labels.rustfs_cluster }} has not been taken up for 30 minutes: a member of the cluster does not serve, or the pool's members are not ready.";
    };
    IdrRustfsPoolTakeUpUnfinished = {
      expr = "max by (rustfs_cluster) (idr_rustfs_pools{${own},state=\"committing\"}) > 0";
      for = "5m";
      annotations.summary = "RustFS {{ $labels.rustfs_cluster }} has not finished taking up a pool for 5 minutes, and refuses writes until every member has: start the member that is down, or retire its place for a new one.";
    };
    IdrRustfsPlaceEmpty = {
      expr = "max by (rustfs_cluster) (idr_rustfs_empty_places{${own}}) > 0";
      for = "30m";
      annotations.summary = "A place of RustFS {{ $labels.rustfs_cluster }} whose member was retired has been empty for 30 minutes: its drives are missing from their sets until a new member takes it.";
    };
    IdrRustfsAccessNotApplied = {
      expr = "time() - max by (${members}) (idr_rustfs_access_applied_time_seconds{${own}}) > 900";
      for = "5m";
      annotations.summary = "No member of RustFS {{ $labels.rustfs_cluster }} has found or made the declared buckets, policies and users in place for 15 minutes: steps fail, or the member that holds the lease has another declaration than the newest.";
    };
    IdrRustfsAccessRefused = {
      expr = "max by (${members}) (idr_rustfs_access_refused{${own}}) > 0";
      for = "15m";
      annotations.summary = "RustFS {{ $labels.rustfs_cluster }} refuses declared buckets, policies or users; the journal of the control unit that holds the lease names them.";
    };
    IdrRustfsRebalanceFailed = {
      expr = "max by (rustfs_cluster) (idr_rustfs_rebalance_failed{${own}}) > 0";
      for = "15m";
      annotations.summary = "The rebalance of RustFS {{ $labels.rustfs_cluster }} for a pool that joined failed.";
    };
    IdrRustfsControlFailing = {
      expr = "sum by (rustfs_cluster, source, machine) (increase(idr_rustfs_control_failures_total{${own}}[15m])) > 3";
      for = "5m";
      annotations.summary = "The control unit of {{ $labels.source }} on {{ $labels.machine }} keeps failing its passes over RustFS {{ $labels.rustfs_cluster }}.";
    };
    IdrRustfsControlCostly = {
      expr = "sum by (rustfs_cluster, source, machine) (rate(idr_rustfs_control_cpu_seconds_total{${own}}[15m])) > 0.2 or sum by (rustfs_cluster, source, machine) (increase(idr_rustfs_control_busy_seconds_total{${own}}[30m])) > 600";
      for = "5m";
      annotations.summary = "The control unit of {{ $labels.source }} on {{ $labels.machine }} uses more than a fifth of a core, or its passes over RustFS {{ $labels.rustfs_cluster }} took more than ten of the last 30 minutes.";
    };
    # A pass that takes a pool up can last a quarter of an hour.
    IdrRustfsMetricsStale = {
      expr = "time() - node_textfile_mtime_seconds{${own},file=~\"(.*/)?control[.]prom\"} > 1200 or (up{${own},endpoint=\"files\"} unless on (machine, source) idr_rustfs_control_lease{${own}})";
      for = "10m";
      annotations.summary = "The control unit of {{ $labels.source }} on {{ $labels.machine }} does not report: the other alerts of RustFS {{ $labels.rustfs_cluster }} tell nothing of this member.";
    };
  };
  userSecrets = lib.mapAttrsToList (_: user: user.secretKey) users;
  tcp = port: {
    proto = "tcp";
    inherit port;
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "Replacing the RustFS root key on ${unit} invalidates temporary credentials and console sessions." [cfg.secretKey])
    (top.idr-lib.blockSecretRotation "RustFS members of ${unit} must use the same RPC secret."
      (lib.optional clustered cfg.cluster.rpcSecret))
    (top.idr-lib.blockSecretRotation "RustFS on ${unit} needs overlapping access keys. Use client rotation or coordinate the change with all callers."
      (lib.mapAttrsToList (_: user: user.secretKey) cfg.users
        ++ lib.concatMap (client: lib.attrValues client.keys) (lib.attrValues (removeAttrs cfg.clients (lib.attrNames rotations)))))
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    top.self.modules.service.envoy-gateways
    # Only the clients' services set them; declared here too, so that the
    # option reference lists them.
    (lib.modules.importApply ./client-options.nix top)
    ({options, ...}: {
      config = lib.optionalAttrs (options ? idr.stateDirectories) {
        idr.stateDirectories = lib.listToAttrs (map (number: lib.nameValuePair (driveName number) (stateOf number)) numbers) // {targets = stateOf "targets";};
      };
    })
  ];

  options.idr.rustfs = {
    package = mkOption {
      type = types.package;
      default = top.self.packages.${system}.rustfs;
      defaultText = lib.literalExpression "inputs.idr.packages.\${system}.rustfs";
      description = "RustFS package to run, 1.1 or later.";
    };
    port = mkOption {
      type = types.port;
      default = 9000;
      description = "TCP port of the S3 API, which the members also reach each other on. A cluster keeps it for good.";
    };
    console = {
      enable = lib.mkEnableOption "RustFS's web console, on a port of its own";
      port = mkOption {
        type = types.port;
        default = 9001;
        description = "TCP port of the console.";
      };
    };
    drives = mkOption {
      type = types.ints.between 1 64;
      default = 1;
      description = ''
        Drives of each member. The first is the data directory `default`,
        the others are `drive2`, `drive3` and so on: map each to a
        filesystem of its own in `idr.dataDirs`. A cluster keeps the number
        for good.
      '';
    };
    accessKey = mkOption {
      type = types.strMatching accessKeyPattern;
      example = "admin";
      description = "Access key of the root user, the same on every member.";
    };
    secretKey = mkOption {
      type = top.idr-lib.types.secret;
      description = "Secret key of the root user, of eight characters or more, the same on every member. A changed key restarts the members by turns.";
    };
    settings = mkOption {
      type = types.attrsOf (types.nullOr (types.oneOf [types.bool types.int types.str top.idr-lib.types.settingsSecret]));
      default = {};
      example = lib.literalExpression ''
        {
          RUSTFS_REGION = "eu-central-1";
          RUSTFS_STORAGE_CLASS_STANDARD = "EC:2";
          RUSTFS_IAM_MASTER_KEY = config.idr.secrets.iam-master-key;
        }
      '';
      description = ''
        RustFS's environment variables, by name. `null` drops a default of
        the module. A secret becomes its content, or its path under a name
        of a file: one that ends in
        ${lib.concatMapStringsSep ", " (name: "`_${name}`") fileNames},
        also before a target's ID. A change restarts the members by turns.
        The module sets the volumes, the addresses, the root keys and the
        members' own settings.
      '';
    };
    buckets = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          objectLock = mkOption {
            type = types.bool;
            default = false;
            description = "Create the bucket with object locking, which S3 turns on at creation alone.";
          };
          versioning = mkOption {
            type = types.nullOr types.bool;
            default = null;
            description = "Keep object versions, or suspend versioning. Null leaves the bucket's versioning as it is.";
          };
          quota = mkOption {
            type = types.nullOr types.ints.positive;
            default = null;
            example = 107374182400;
            description = "Hard limit of the bucket's size in bytes. Null leaves the bucket's quota as it is.";
          };
          policy = mkOption {
            type = types.nullOr json;
            default = null;
            description = "The bucket's policy, in S3's JSON. Null leaves the bucket's policy as it is.";
          };
          configuration = mkOption {
            type = types.attrsOf json;
            default = {};
            example = lib.literalExpression ''
              {
                lifecycle.Rule = [
                  {
                    ID = "expire";
                    Status = "Enabled";
                    Filter.Prefix = "";
                    Expiration.Days = 30;
                  }
                ];
              }
            '';
            description = ''
              S3's configurations of the bucket, by subresource:
              ${lib.concatMapStringsSep ", " (name: "`${name}`") (lib.attrNames configurations)}.
              Each is written as the elements of its XML below the root
              element: an attribute set is an element's children, and a list
              repeats the element.
            '';
          };
        };
      });
      default = {};
      description = "Buckets that the cluster creates and keeps as declared, by name. A bucket that is no longer declared stays, with its objects.";
    };
    policies = mkOption {
      type = types.attrsOf json;
      default = {};
      example = lib.literalExpression ''
        {
          reports-read = {
            Version = "2012-10-17";
            Statement = [
              {
                Effect = "Allow";
                Action = ["s3:GetObject" "s3:ListBucket"];
                Resource = ["arn:aws:s3:::reports" "arn:aws:s3:::reports/*"];
              }
            ];
          };
        }
      '';
      description = "Policies for users, by name, in the JSON of AWS's IAM. A policy that leaves the configuration is removed.";
    };
    users = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          secretKey = mkOption {
            type = top.idr-lib.types.secret;
            description = "The access key's secret key, of eight characters or more.";
          };
          policies = mkOption {
            type = types.listOf types.nonEmptyStr;
            default = [];
            example = ["readonly"];
            description = "Names of the user's policies: declared ones, or RustFS's own ${lib.concatMapStringsSep ", " (name: "`${name}`") builtin}.";
          };
        };
      });
      default = {};
      description = "Users besides those of the clients, by access key. A user that leaves the configuration is removed.";
    };
    clients = mkOption {
      type = types.attrsOf (types.submodule ({name, ...}: let
        client = cfg.clients.${name};
      in {
        options = {
          meshId = mkOption {
            type = types.nullOr (types.strMatching "[0-9a-f]{12}");
            default = null;
            description = "The client's mesh ID. Omit it and psk for a client in the same private network namespace.";
          };
          psk = mkOption {
            type = types.nullOr top.idr-lib.types.secret;
            default = null;
            description = "WireGuard preshared key for a mesh client.";
          };
          keys = mkOption {
            type = types.attrsOf top.idr-lib.types.secret;
            example = lib.literalExpression ''{orders-2026 = {sopsFile = ./orders-s3.enc.json; key = "secret";};}'';
            description = "The client's access keys, each with its secret key. All of them are accepted, so a second one replaces the first without an interruption.";
          };
          rotation = top.idr-lib.loginRotationOption;
          activeKey = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            defaultText = lib.literalMD "the key of `keys`, while it is the only one";
            description = "The access key that the client's service uses, one of `keys`. Name a new key here only once the members have it: RustFS refuses a key that it was asked for too early for up to a minute more.";
          };
          policy = mkOption {
            type = types.nullOr json;
            default = null;
            description = "Policy of the client alone, in the JSON of AWS's IAM. Without one and without `policies`, its keys reach nothing.";
          };
          policies = mkOption {
            type = types.listOf types.nonEmptyStr;
            default = [];
            description = "Names of further policies of the client, as a user's `policies`.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = ''
              Module for the client's service to import. Provides the
              active key and `idr.rustfs-client.<name>`. For a mesh client
              it also peers the service with the members. Its PSK and keys
              must then have sources the service's machine can read.
            '';
          };
        };
        config.module = lib.modules.importApply ./client.nix {
          inherit top name;
          client = {
            inherit (client) psk meshId;
            rotating = client.rotation != null;
            accessKey = activeKey name client;
            secretKey = clientKeys.${name}.${activeKey name client} or (throw "RustFS client ${name} has no key ${activeKey name client}.");
          };
          server = {
            inherit unit;
            inherit (config.idr.network) namespace;
            inherit (mesh) id;
            peer = mesh.peers.${client.meshId}.module;
            inherit (cfg) port;
            inherit region;
          };
        };
      }));
      default = {};
      description = "Services that use RustFS, each with access keys of its own. The members open the S3 API to each one. A client that leaves the configuration loses its keys.";
    };
    gateways = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          s3 = mkOption {
            type = types.listOf types.nonEmptyStr;
            default = [];
            example = ["s3.example.com"];
            description = "Domains at which the gateway leads to the S3 API of any member that serves, with buckets in the path. The members' administration API is not served there.";
          };
          console = mkOption {
            type = types.listOf types.nonEmptyStr;
            default = [];
            example = ["storage.example.com"];
            description = "Domains at which the gateway leads to the web console of any member that serves, with the APIs that the console calls.";
          };
        };
      });
      default = {};
      description = ''
        Ingress gateways of `idr.envoy.gateways`, by their names there, that
        lead people and outside programs to RustFS over HTTPS. The S3
        domains get connections of their own at the gateway, whose paths
        reach RustFS as the client sent them.
      '';
    };
    otlp = {
      metrics = mkOption {
        type = types.bool;
        default = collecting;
        defaultText = lib.literalMD "whether the machine has a telemetry collector";
        description = "Send RustFS's metrics to the machine's telemetry collector with OTLP.";
      };
      traces = lib.mkEnableOption "sending RustFS's traces to the machine's telemetry collector with OTLP, by `settings.RUSTFS_OBS_SAMPLE_RATIO` of the requests";
    };
    cluster = {
      members = mkOption {
        type = types.nullOr (types.ints.between 1 1024);
        default = null;
        example = 4;
        description = ''
          Members of each pool, on machines of their own. Set it to run a
          cluster: the first members to start form the first pool, and each
          further group of as many joins as a pool. Leave it null for one
          member that never becomes a cluster. A cluster keeps the number
          for good.
        '';
      };
      rpcSecret = mkOption {
        type = top.idr-lib.types.secret;
        description = "Secret with which the members sign their requests to each other, the same on every member from its first start.";
      };
      rebalance = mkOption {
        type = types.bool;
        default = false;
        description = "Spread the existing objects to a pool once it joined, with RustFS's rebalance. Left off, a new pool takes new objects only. RustFS 1.1.0 can plan a rebalance from outdated usage, and then moves more objects than it needs to.";
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = !local || !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "RustFS ${unit} binds all interfaces. Set idr.network.join to a private namespace or enable the mesh.";
      }
      {
        assertion = !local || (cfg.cluster.members == null && cfg.gateways == {} && peers == {});
        message = "RustFS ${unit} needs the mesh for cluster pools, ingress gateways and clients with a mesh ID.";
      }
      {
        assertion = lib.all (client: (client.meshId == null) == (client.psk == null)) (lib.attrValues cfg.clients);
        message = "Set meshId and psk together for each RustFS mesh client of ${unit}.";
      }
      {
        assertion = lib.versionAtLeast (lib.getVersion cfg.package) "1.1";
        message = "idr.rustfs of service ${unit} requires RustFS 1.1 or later.";
      }
      {
        assertion = ownedSet == [];
        message = "idr.rustfs.settings of service ${unit} sets variables that the module manages: ${lib.concatStringsSep ", " ownedSet}.";
      }
      {
        assertion = !cfg.console.enable || cfg.console.port != cfg.port;
        message = "idr.rustfs of service ${unit} needs distinct ports for the S3 API and the console.";
      }
      {
        assertion = !clustered || cfg.cluster.members * cfg.drives >= 2;
        message = "idr.rustfs.cluster of service ${unit}: a pool has two drives or more, as cluster.members times drives.";
      }
      {
        assertion = poolDrives == 1 || setSizes != [];
        message = "idr.rustfs of service ${unit}: RustFS divides the ${toString poolDrives} drives of a pool into sets of 2 to 16 drives, and none of these sizes divides them.";
      }
      {
        assertion = settingSecrets ? RUSTFS_ERASURE_SET_DRIVE_COUNT || (setSize != null && (setSize == 0 || poolDrives == 1 || lib.elem setSize setSizes));
        message = "idr.rustfs.settings.RUSTFS_ERASURE_SET_DRIVE_COUNT of service ${unit} must be 0 for automatic selection or a set size from 2 to 16 that divides the pool's ${toString poolDrives} drives.";
      }
      {
        assertion = !clustered || cfg.cluster.members <= 16 || setSize != 0 || lib.any (size: lib.mod cfg.cluster.members size == 0) setSizes;
        message = "idr.rustfs.cluster of service ${unit}: RustFS spreads a set of 2 to 16 drives evenly over the ${toString cfg.cluster.members} members of a pool, and none of these sizes divides them. Choose another number of members, or the size with settings.RUSTFS_ERASURE_SET_DRIVE_COUNT.";
      }
      {
        assertion = invalidBuckets == [];
        message = "idr.rustfs.buckets of service ${unit}: a bucket's name has 3 to 63 lower-case letters, digits, dots and hyphens, begins and ends with a letter or a digit, and cannot be rustfs, look like an IPv4 address or contain '..', '.-' or '-.'. Invalid names: ${lib.concatStringsSep ", " invalidBuckets}.";
      }
      {
        assertion = suspended == [];
        message = "idr.rustfs.buckets of service ${unit} cannot suspend versioning on buckets with object lock or replication: ${lib.concatStringsSep ", " suspended}.";
      }
      {
        assertion = lib.all (bucket: lib.all (name: configurations ? ${name}) (lib.attrNames bucket.configuration)) (lib.attrValues cfg.buckets);
        message = "idr.rustfs.buckets of service ${unit}: a configuration is one of ${lib.concatStringsSep ", " (lib.attrNames configurations)}.";
      }
      {
        assertion = !clustered || lib.isAttrs mesh.instanceName;
        message = "idr.rustfs.cluster of service ${unit} needs a generated mesh instance name, so that a new drive cannot take a member's place. Leave idr.mesh.instanceName at its default.";
      }
      {
        assertion = !clustered || (mesh.peers.${mesh.id}.psk or null) != null;
        message = "idr.rustfs.cluster of service ${unit}: the members reach each other with idr.mesh.peers.${mesh.id}.psk.";
      }
      {
        assertion = !(clustered || cfg.drives > 1) || lib.all (number: (config.idr.dataDirs.${driveName number}.path or null) != null) numbers;
        message = "idr.rustfs of service ${unit} needs idr.dataDirs.${lib.concatMapStringsSep ", " driveName numbers}, each on a filesystem of its own: RustFS takes no two drives on one, and fills a replaced drive again only on its own.";
      }
      {
        assertion = lib.all (client:
          if client.activeKey == null
          then lib.length (lib.attrNames client.keys) == 1
          else client.keys ? ${client.activeKey}) (lib.attrValues cfg.clients);
        message = "idr.rustfs.clients of service ${unit}: each client has keys, and with several of them its activeKey is one of them.";
      }
      {
        assertion = shared == [];
        message = "idr.rustfs of service ${unit} gives these access keys to more than one user or client: ${lib.concatStringsSep ", " shared}.";
      }
      {
        assertion = invalidKeys == [];
        message = "idr.rustfs of service ${unit}: a user or client access key has 3 to 128 characters, excludes whitespace, '=', ',', '/' and '\\', and is not the root user's. Invalid keys: ${lib.concatStringsSep ", " invalidKeys}.";
      }
      {
        assertion = duplicatePolicies == [];
        message = "idr.rustfs.policies of service ${unit} duplicates policies generated by clients: ${lib.concatStringsSep ", " duplicatePolicies}.";
      }
      {
        assertion = invalidPolicies == [];
        message = "idr.rustfs.policies of service ${unit} needs names without whitespace or empty, '.' or '..' path components. Names assigned to users or clients cannot contain commas. Invalid policies: ${lib.concatStringsSep ", " invalidPolicies}.";
      }
      {
        assertion = lib.all (name: !lib.elem name builtin) (lib.attrNames policies);
        message = "idr.rustfs.policies of service ${unit} cannot replace RustFS's own policies ${lib.concatStringsSep ", " builtin}.";
      }
      {
        assertion = unknownPolicies == [];
        message = "idr.rustfs of service ${unit}: users or clients name policies that are neither declared nor RustFS's own: ${lib.concatStringsSep ", " unknownPolicies}.";
      }
      {
        assertion = local || lib.all (client: client.meshId != mesh.id) (lib.attrValues peers);
        message = "idr.rustfs.clients of service ${unit} are other services than this one.";
      }
      {
        assertion = lib.all (gateway: gateway.s3 != [] || gateway.console != []) (lib.attrValues cfg.gateways);
        message = "Give each of idr.rustfs.gateways of service ${unit} domains for s3 or the console.";
      }
      {
        assertion = lib.all (gateway: gateway.console == []) (lib.attrValues cfg.gateways) || cfg.console.enable;
        message = "idr.rustfs.gateways of service ${unit} lead to the console, which needs idr.rustfs.console.enable.";
      }
      {
        assertion = !clustered || !mesh.singleton.enable;
        message = "idr.rustfs.cluster of service ${unit} needs independent mesh instances.";
      }
    ];

    idr.rustfs.settings = lib.mapAttrs (_: mkDefault) ({
        # RustFS logs errors alone by default.
        RUSTFS_OBS_LOGGER_LEVEL = "info";
        RUSTFS_CHECK_UPDATE = false;
        # What a target of events or of audit records has not taken yet.
        # RustFS's own directory for it is not the unit's to write.
        RUSTFS_TARGET_STORE_DIR = "/var/lib/${instance}-targets";
      }
      // lib.optionalAttrs (cfg.otlp.metrics || cfg.otlp.traces) {
        RUSTFS_OBS_ENDPOINT = "http://${config.idr.telemetry.otlp.http}";
        RUSTFS_OBS_METRICS_EXPORT_ENABLED = cfg.otlp.metrics;
        RUSTFS_OBS_TRACES_EXPORT_ENABLED = cfg.otlp.traces;
        # The journal has the logs, which RustFS otherwise sends there alone.
        RUSTFS_OBS_LOGS_EXPORT_ENABLED = false;
        RUSTFS_OBS_LOG_STDOUT_ENABLED = true;
      }
      // lib.optionalAttrs (gateways != {}) {
        RUSTFS_TRUSTED_PROXY_EXTRA_NETWORKS = lib.concatMapStringsSep "," (name:
          top.idr-lib.meshRange {
            inherit (mesh) ipv6Prefix;
            inherit (config.idr.envoy.gateways.${name}) id;
          }) (lib.attrNames gateways);
      }
      // lib.optionalAttrs clustered {
        # A member of a pool that joins waits for the cluster to take it up.
        RUSTFS_POOL_JOIN_WAIT_TIMEOUT_SECS = 86400;
      });

    # The users' secret keys for the unit that applies the declared access.
    idr.secrets.access-keys = {
      secrets = lib.mapAttrs' (key: user: lib.nameValuePair (inputOf key) user.secretKey) issued;
      exec = lib.concatStringsSep " " ([(toString (pkgs.writers.writeNu "rustfs-access-keys" (builtins.readFile ./keys.nu)))] ++ lib.mapAttrsToList (key: _: lib.escapeShellArg "${key}=${inputOf key}") issued);
    };
    # The members take a new root key by turns. The unit that changes the
    # cluster asks all of them meanwhile, so it also has the key before.
    idr.secrets.previous-secret-key.previousOf = cfg.secretKey;
    idr.secrets-used = secrets ++ userSecrets ++ lib.mapAttrsToList (_: client: client.psk) peers;
    idr.secrets-restarts = lib.unique (map (secret: secret.restartTarget) secrets);
    # A changed key of a user reaches RustFS through the API.
    idr.secrets-restarts-units.control =
      [userKeys.restartTarget cfg.secretKey.restartTarget previousKey.restartTarget]
      ++ lib.mapAttrsToList (_: login: login.previous.restartTarget) rotations;

    idr.network.units = lib.optional local "control";
    idr.mesh = lib.mkIf mesh.enable {
      instanceName = lib.mkIf clustered (mkDefault {generate = true;});
      aliases = lib.mkIf clustered pools;
      shared = [applied];
      declarations.${access} = {
        file = accessDeclaration;
        secrets = [userKeys];
        inherit lease;
      };
      units = ["control"];
      peers = lib.mkMerge (
        lib.optional clustered {${mesh.id}.inbound.rustfs = tcp cfg.port;}
        # A definition per client, so that clients of one service must agree
        # on its PSK.
        ++ lib.mapAttrsToList (_: client: {
          ${client.meshId} = {
            inherit (client) psk;
            inbound.s3 = tcp cfg.port;
          };
        })
        peers
        ++ lib.mapAttrsToList (name: gateway: {
          ${config.idr.envoy.gateways.${name}.id}.inbound = {
            s3 = lib.mkIf (gateway.s3 != []) (tcp cfg.port);
            console = lib.mkIf (gateway.console != []) (tcp cfg.console.port);
          };
        })
        gateways
      );
      healthChecks.ready.http = {
        inherit (cfg) port;
        path = "/health/ready";
      };
      # Members waiting for a pool are registered but hold no serving
      # drives. Check the active pools, one restart at a time, so two
      # checks cannot both count on the other's drives.
      rolling = lib.mkIf clustered {
        enable = mkDefault true;
        maxUnavailable = mkDefault "100%";
        maxConcurrency = mkDefault 1;
        restartCheck = mkDefault [(lib.getExe top.self.packages.${system}.idr-rustfs-cli) unit "restart-check" "300"];
      };
    };

    idr.telemetry = {
      labels.rustfs_cluster = label;
      metrics.control = {
        format = "prometheus";
        file = controlMetrics;
      };
      metrics.rustfs = lib.mkIf cfg.otlp.metrics {};
      traces.rustfs = lib.mkIf cfg.otlp.traces {};
      alerts."idr-${instance}".rules = lib.mapAttrsRecursive (_: mkDefault) alerts;
      # The service can run under any name, which the dashboard's queries
      # take from the variable source.
      dashboards.rustfs = {
        file = ./dashboards/rustfs.json;
        folder = mkDefault "RustFS";
        sourceVariable = "source";
        inputs.metrics.signal = "metrics";
      };
    };

    idr.envoy.gateways =
      lib.mapAttrs (name: gateway: {
        ingress = {
          # HTTP/3 has no connections of a service's own.
          tlsListeners = lib.mkIf (gateway.s3 != []) (mkDefault ["https"]);
          # An object's key and a request's signature take the path byte
          # for byte, and S3 names an object's metadata in headers, also
          # with underscores. A request for another host on these
          # connections would reach that host's routes so, past the rules
          # that count on a normalized path: the connections have a route
          # table of their own.
          chain = lib.mkIf (gateway.s3 != []) {
            serverNames = gateway.s3;
            connectionManager = {
              normalize_path = false;
              merge_slashes = false;
              path_with_escaped_slashes_action = "KEEP_UNCHANGED";
              common_http_protocol_options.headers_with_underscores_action = "ALLOW";
              rds.route_config_name = s3Cluster;
            };
          };
          envoy = {
            meshClusters =
              lib.optionalAttrs (gateway.s3 != []) {
                ${s3Cluster} = {
                  peer = mesh.id;
                  inherit (cfg) port;
                };
              }
              // lib.optionalAttrs (gateway.console != []) {
                ${consoleCluster} = {
                  peer = mesh.id;
                  inherit (cfg.console) port;
                };
              };
            # A login with OpenID Connect ends at the member that began it.
            resources.clusters = lib.optional (gateway.console != []) {
              name = consoleCluster;
              lb_policy = "MAGLEV";
            };
            resources.routes =
              [
                {
                  name = config.idr.envoy.gateways.${name}.ingress.routes;
                  virtual_hosts =
                    lib.optional (gateway.s3 != []) (misdirected "${s3Cluster}-misdirected" (withPorts gateway.s3))
                    ++ lib.optional (gateway.console != []) (forwarded
                      // {
                        name = consoleCluster;
                        domains = withPorts gateway.console;
                        routes =
                          map refuse internal
                          ++ [
                            refuseServices
                            (lib.recursiveUpdate (forward consoleCluster) {
                              route.hash_policy = [
                                {
                                  cookie = {
                                    name = "idr-rustfs-member";
                                    ttl = "0s";
                                    path = "/";
                                  };
                                }
                              ];
                            })
                          ];
                      });
                }
              ]
              ++ lib.optional (gateway.s3 != []) {
                name = s3Cluster;
                virtual_hosts = [
                  (forwarded
                    // {
                      name = s3Cluster;
                      domains = withPorts gateway.s3;
                      routes = map refuse (internal ++ administration) ++ [refuseServices (forward s3Cluster)];
                    })
                  (misdirected "${s3Cluster}-misdirected" ["*"])
                ];
              };
          };
        };
      })
      gateways;

    configData."rustfs.json".text = builtins.toJSON declaration;
    # For idr-rustfs-cli.
    configData."rustfs-cli.json".text = builtins.toJSON {
      version = 1;
      program = idr-rustfs;
      rc = lib.getExe pkgs.rustfs-cli;
      meshDirectory = declaration.control.directory;
      inherit (cfg) accessKey port;
      secretKey = toString cfg.secretKey.path;
    };

    process.argv = [idr-rustfs "start" declarationPath];

    systemd.service = {
      description = "RustFS ${unit}";
      # The units name the declaration by a path that stays, so they restart
      # for what they read of it: the member for all but the control unit's
      # part.
      restartTriggers = [(builtins.toJSON (declaration // {control = null;} // lib.optionalAttrs clustered {cluster = removeAttrs declaration.cluster ["rebalance"];}))];
      environment =
        lib.mapAttrs (_: render) (removeAttrs settings (lib.attrNames settingSecrets))
        // {
          RUSTFS_ADDRESS = "[::]:${toString cfg.port}";
          RUSTFS_ACCESS_KEY = render cfg.accessKey;
          RUSTFS_CONSOLE_ENABLE = lib.boolToString cfg.console.enable;
          RUSTFS_CONSOLE_ADDRESS = lib.mkIf cfg.console.enable "[::]:${toString cfg.console.port}";
        };
      serviceConfig = {
        Type = "notify";
        ExecStartPre = lib.optional clustered "+${idr-rustfs} place ${declarationPath} ${mesh.sharedDirectory}";
        StateDirectory = map (number: "${instance}-${number}") (numbers ++ ["targets"]);
        StateDirectoryMode = "0700";
        # Its mode stays the default, as it would be that of the mesh's
        # readiness directory too, which the mesh's agent reads.
        RuntimeDirectory = instance;
        # At the preset's priority, beside its own.
        TemporaryFileSystem = mkDefault ["${drivesDirectory}:rw,nosuid,nodev,noexec,mode=1777"];
        LoadCredential =
          ["secret-key:${cfg.secretKey.path}"]
          ++ lib.optional clustered "rpc-secret:${cfg.cluster.rpcSecret.path}"
          ++ lib.mapAttrsToList (key: secret: "${credentialOf key}:${secret.path}") settingSecrets;
        LimitNOFILE = 1048576;
        # A member waits for its place, and RustFS for enough of its drives.
        TimeoutStartSec = "infinity";
        TimeoutStopSec = mkDefault "2min";
        Restart = "always";
        RestartSec = 5;
      };
    };

    # Root proposes values to the mesh, or writes the access record in
    # the root-owned directory beside the first drive.
    idr.preset.units.control.enable = false;
    systemd.services.control = {
      description = "Changes to the RustFS cluster of ${unit}";
      # On the mesh the controller also reports a member that is still starting.
      wants = ["idr-secrets-for-${unit}.target"];
      wantedBy = lib.optional local "${unit}.service";
      partOf = lib.optional local "${unit}.service";
      after = ["idr-secrets-for-${unit}.target"] ++ lib.optional local "${unit}.service";
      restartTriggers = [config.configData."rustfs.json".text];
      serviceConfig = hardening.service {
        DynamicUser = local && storage == null;
        StateDirectory = lib.mkIf (local && storage == null) "${instance}-control";
        # Proposals are renamed from drafts into the workload's directory on
        # the same mount.
        ReadWritePaths =
          if local
          then lib.optional (storage != null) storage
          else ["/var/lib/idr-mesh"];
        # The machine may already advertise the next deployment's secrets.
        ExecStartPre = lib.mkIf mesh.enable (lib.escapeShellArgs [(lib.head accessCheck) "seal" loadedAccess accessDeclaration "%d/access-keys"]);
        ExecStart = "${idr-rustfs} control ${declarationPath}";
        RuntimeDirectory = "${instance}-control";
        LoadCredential =
          ["secret-key:${cfg.secretKey.path}" "previous-secret-key:${previousKey.path}" "access-keys:${userKeys.path}"]
          ++ lib.mapAttrsToList (key: previous: "${previous.credential}:${users.${key}.secretKey.path}") retiring;
        Restart = "always";
        RestartSec = 5;
      };
    };
  };
}
