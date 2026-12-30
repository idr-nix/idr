# nix-grpc-daemon fronts a nix-daemon on its machine as a store, a builder,
# a scheduler, or all of them.
#
# The daemon reads its certificate, its callers' authorities and its tokens
# again while it runs, so they reach it as the files themselves, which its
# user reads through the secrets' groups, and never as copies made at its
# start. Nothing secret is in its arguments or in the store.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  cfg = config.idr.nix-grpc-store;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  packages = import ./packages.nix {
    inherit lib pkgs;
    source = top.inputs.nix-grpc-store;
  };

  # idr's systemd module names the unit; without it, the directory of the
  # configuration data has its name.
  unit = config.systemd.unitName or (baseNameOf (dirOf config.configData."nix-grpc-store.json".path));
  # The dynamic user and the cache directory, of at most 31 characters, as
  # user names are. Not /run/nix-grpc-store, where clients look for credentials.
  instance =
    if builtins.match "[A-Za-z0-9_-]{1,22}" unit != null
    then "nix-grpc-${unit}"
    else "nix-grpc-${builtins.substring 0 16 (builtins.hashString "sha256" unit)}";
  spool = "/var/cache/${instance}";

  builder = lib.elem "builder" cfg.roles;
  scheduler = lib.elem "scheduler" cfg.roles;
  mesh = config.idr.mesh;
  meshId = mesh.id;
  meshName = "${meshId}.mesh";
  meshBundles = "/run/idr-mesh/trust/spiffe.json";
  machineSocket = "/nix/var/nix/daemon-socket/socket";
  # The service of modules.service.nix-daemon that backend.daemon names, as
  # the machine gives its `idr.nix-daemon`; null for the machine's own.
  nixDaemon = cfg.backend.nixDaemon;
  isolated = cfg.backend.daemon != null && nixDaemon != null;
  # A nix-daemon that idr configures, rather than one at a socket of the
  # operator's.
  managed =
    cfg.proxySocket
    == (
      if isolated
      then nixDaemon.socket
      else machineSocket
    );
  # A daemon with a store of its own is reached with its root, under which
  # the workload reads the store's paths and logs.
  backendStore =
    if isolated && managed
    then nixDaemon.store
    else (import ./uri.nix {inherit lib;}).unixStore cfg.proxySocket;
  # The netrc file of a private cache, as the nix-daemon behind the workload
  # reads it.
  backendNetrc =
    if netrc == null
    then null
    else if isSecret files.niks3-netrc
    then files.niks3-netrc
    else {path = netrc;};
  # The host, without brackets, and the port of a `host:port` address.
  split = address: let
    parts = builtins.match "(.*):([0-9]+)" address;
  in {
    host = lib.removeSuffix "]" (lib.removePrefix "[" (lib.head parts));
    port = lib.toInt (lib.last parts);
  };
  listening = split cfg.listen;
  metrics = lib.mapNullable split cfg.metricsListen;

  inherit (top.idr-lib) isSecret;
  oidcFiles = {
    ca_file = "ca";
    bearer_token_file = "bearer";
  };
  oidcSecret = name: field: "oidc-${name}-${oidcFiles.${field}}";
  cacheCredentials =
    if cfg.niks3 == null
    then null
    else cfg.niks3.cacheCredentials;
  # The host of cacheUrl, an IPv6 address without brackets, as curl looks
  # it up in a netrc file.
  cacheHost = let
    parts =
      if cfg.niks3 == null || cfg.niks3.cacheUrl == null
      then null
      else builtins.match "https?://([^/?#@]*@)?(\\[([^]]+)]|[^]/?#:[]+).*" cfg.niks3.cacheUrl;
  in
    if parts == null
    then null
    else if lib.elemAt parts 2 != null
    then lib.elemAt parts 2
    else lib.elemAt parts 1;
  # The files that may be secrets, by name. A path literal is copied to the
  # store, as a public file is.
  files =
    {
      tls-certificate = cfg.tls.certFile;
      tls-key = cfg.tls.keyFile;
      scheduler-token = cfg.schedulerTokenFile;
    }
    // lib.optionalAttrs (cfg.niks3 != null) {
      niks3-token = cfg.niks3.tokenFile;
      niks3-client-certificate = cfg.niks3.clientCertFile;
      niks3-client-key = cfg.niks3.clientKeyFile;
      niks3-netrc =
        if cacheCredentials != null
        then config.idr.secrets.niks3-netrc
        else cfg.niks3.netrcFile;
    }
    // lib.optionalAttrs (cfg.oidc != null) (lib.concatMapAttrs (name: provider:
      lib.mapAttrs' (field: _: lib.nameValuePair (oidcSecret name field) provider.${field}) oidcFiles)
    cfg.oidc.providers);
  secrets = lib.filterAttrs (_: value: value != null && isSecret value) files;
  pathOf = name: let
    value = files.${name};
  in
    if value == null
    then null
    else if isSecret value
    then toString value.path
    else "${value}";
  netrc =
    if cfg.niks3 == null
    then null
    else pathOf "niks3-netrc";
  inStore = path: path != null && lib.hasPrefix "${builtins.storeDir}/" path;
  # A file that would be in the store, which every user reads. A Nix path
  # would be copied there, so its location is not interpolated to tell.
  exposed = name: let
    value = files.${name};
  in
    value
    != null
    && (lib.isPath value
      || inStore (
        if isSecret value
        then pathOf name
        else toString value
      ));

  meshCertificate = mesh.tls.certificates.nix-grpc-store;
  meshTls = mesh.enable && cfg.tls.mesh.enable;
  certificate =
    if meshTls
    then meshCertificate.cert
    else pathOf "tls-certificate";
  key =
    if meshTls
    then meshCertificate.key
    else pathOf "tls-key";
  tls = certificate != null;
  # With a mesh certificate, callers are told by the mesh identities of the
  # services that this one trusts, as a farm's member tells its balancer.
  bundles =
    if cfg.tls.clientSpiffeBundlesFile != null
    then "${cfg.tls.clientSpiffeBundlesFile}"
    else if meshTls && cfg.tls.clientCaFile == null
    then meshBundles
    else null;
  clientCa =
    if cfg.tls.clientCaFile == null
    then null
    else "${cfg.tls.clientCaFile}";
  verifiesClients = clientCa != null || bundles != null;
  authenticates = verifiesClients || cfg.oidc != null;
  # Whether port entries, as the mesh's options have them, include the
  # listener's.
  covers = lib.any (entry:
    entry.proto
    == "tcp"
    && (
      if lib.isInt entry.port
      then entry.port == listening.port
      else entry.port.from <= listening.port && listening.port <= entry.port.to
    ));
  # Check the receiving port, including remapped publications.
  published = covers config.idr.network.published;
  # Peers besides a farm's gateway that may reach the listener's port.
  localGrants = lib.attrNames (lib.filterAttrs (_: covers) config.idr.network.localInbound);
  proxyGrants = lib.filter (proxy:
    proxy.proto == "tcp" && lib.hasSuffix ":${toString listening.port}" proxy.target)
  config.idr.network.proxyTargets;
  opened = lib.attrNames (lib.filterAttrs (_: peer: covers peer.activeInbound) (removeAttrs config.idr.mesh.peers (lib.optional (cfg.farm != null) gatewayId)));

  # A farm's member knows its balancer and the other members by their mesh
  # certificates, or, without them, by the mesh alone, which lets nobody
  # else reach its port: whoever comes there without a token is one of them.
  certified = cfg.farm != null && meshTls;
  plain = mesh.enable && cfg.farm != null && !cfg.tls.mesh.enable;
  # The farm's gateway, as `idr.envoy.gateways` has it.
  gatewayId = config.idr.envoy.gateways.${cfg.farm.gateway}.id;
  gatewayIdentity = "spiffe://${gatewayId}.mesh/${cfg.farm.spiffe}";
  enabledRules = top.idr-lib.enabledValues cfg.accessRules;
  priorities = lib.groupBy (rule: toString rule.priority) enabledRules;
  clientRules =
    map (rule: {inherit (rule) cn role;})
    (lib.sort (a: b: a.priority < b.priority) enabledRules);
  # The farm's own rules come first, so that no broader one decides for them:
  # the balancer reads the farm's builders as itself, and the nodes join as
  # builders through the balancer, as do tunnelled builders by their
  # certificates' names or SPIFFE IDs. No client's identity is of these: the
  # balancer refuses a client whose certificate names one.
  accessRules =
    lib.optionals certified (
      map (cn: {
        inherit cn;
        role = "trusted";
      }) (
        [gatewayIdentity]
        ++ map (id: "spiffe://${id}.mesh/${cfg.tls.mesh.spiffe}") (lib.unique ([meshId] ++ cfg.farm.members))
        ++ cfg.farm.tunnel.names
        ++ lib.optional (cfg.farm.tunnel.spiffeId != null) "${cfg.farm.tunnel.spiffeId}*"
      )
    )
    ++ clientRules
    # Without rules of the operator's, the farm's own would refuse every
    # other caller: they keep the role that they have without rules.
    ++ lib.optional (certified && clientRules == []) {
      cn = "*";
      role =
        if cfg.trustClients
        then "trusted"
        else "write";
    };
  # Whether a caller may be trusted, by a rule, as anyone, or by a token's
  # `admin` scope.
  grantsTrusted =
    cfg.trustClients
    || plain
    || cfg.anonymousRole == "trusted"
    || lib.any (rule: rule.role == "trusted") accessRules
    || cfg.oidc != null && lib.any (provider: lib.elem "admin" (oidc.scopes provider)) (lib.attrValues cfg.oidc.providers);
  trustedProxies = lib.optional certified gatewayIdentity ++ cfg.trustedProxies;
  schedulerAddress =
    if cfg.scheduler != null
    then cfg.scheduler
    else if mesh.enable && cfg.farm != null && builder
    then "${lib.optionalString plain "http://"}${gatewayId}.mesh:${toString cfg.farm.nodesPort}"
    else null;
  tunnelled = cfg.tunnel.balancers != [];
  # Only the machine knows the workload's current mesh address.
  advertiseMesh = mesh.enable && cfg.advertise == null && builder && schedulerAddress != null && !tunnelled;

  oidc = import ./oidc.nix {inherit lib;} {
    inherit unit;
    settings = cfg.oidc;
    files = name: lib.mapAttrs (field: _: pathOf (oidcSecret name field)) oidcFiles;
  };
  # Where a program of the workload reaches a listener: one on every address
  # at the loopback address.
  local = {
    host,
    port,
  }: let
    reached = lib.defaultTo host (top.idr-lib.listenerAddress host);
  in "${
    if lib.hasInfix ":" reached
    then "[${reached}]"
    else reached
  }:${toString port}";
  metricsAddress =
    if metrics == null
    then null
    else if metrics.host == "localhost"
    then "127.0.0.1"
    else top.idr-lib.listenerAddress metrics.host;
  # The farm whose leadership this scheduler's metrics tell, null without
  # one. Its members may name the gateway differently, but share its mesh ID.
  monitoredFarm =
    if metricsAddress != null && scheduler && cfg.farm != null
    then "${gatewayId}:${cfg.farm.name}"
    else null;
  # The daemon's label is exported_<label> if the operator's telemetry
  # labels have one of its name. `query` takes the name and a selector.
  either = label: matcher: query:
    lib.concatStringsSep " or " [
      (query label ''exported_${label}="",${label}${matcher}'')
      (query "exported_${label}" ''exported_${label}${matcher}'')
    ];
  alertGroup = rules: {rules = lib.mapAttrsRecursive (_: lib.mkDefault) rules;};
  endpoints = {
    probe = local listening;
    scrape = lib.mapNullable local metrics;
  };

  # Upstream's flag renderer, for the options as they are, with the files
  # as their paths and what the farm adds.
  command = import "${top.inputs.nix-grpc-store}/nixos/daemon-args.nix" {
    inherit lib pkgs;
    cfg =
      cfg
      // {
        inherit accessRules trustedProxies;
        # The farm's own nodes and balancer, which have no token.
        anonymousRole =
          if plain && cfg.oidc != null
          then "trusted"
          else cfg.anonymousRole;
        minFree =
          if builder
          then cfg.minFree
          else "0";
        idleTimeout = null;
        tls = {
          certFile = certificate;
          keyFile = key;
          clientCaFile = clientCa;
          clientSpiffeBundlesFile = bundles;
        };
        oidc = lib.mapNullable (_: oidc.json) cfg.oidc;
        scheduler = schedulerAddress;
        schedulerTokenFile = pathOf "scheduler-token";
        niks3 =
          lib.mapNullable (cache: {
            inherit (cache) package url pushFlags;
            tokenFile = pathOf "niks3-token";
            clientCertFile = pathOf "niks3-client-certificate";
            clientKeyFile = pathOf "niks3-client-key";
          })
          cfg.niks3;
        # The daemon's own reads and imports use the same nix-daemon as its builds.
        extraFlags = ["--proxy-store" backendStore] ++ cfg.extraFlags;
      };
  };

  # What the farm's gateway takes from this member: the peering, as of any
  # service behind the gateway, and what the farm's two sides must agree on,
  # so that it is given once. The gateway refuses the clients that claim an
  # identity which the rules above admit, by these same values. `balancer` is
  # the importing service.
  farmModule = farm: balancer: let
    theirs = balancer.config.idr.nix-grpc-store-farm.${farm.name};
    where = "idr.nix-grpc-store.farm of service ${unit}";
    # Whether this scheduler's rules take a tunnelled builder's name, or
    # every name of a glob.
    admitted = name:
      lib.any (glob:
        builtins.match (lib.concatMapStrings (character:
          if character == "*"
          then ".*"
          else lib.escapeRegex character) (lib.stringToCharacters glob))
        name
        != null)
      farm.tunnel.names;
  in {
    imports = [
      config.idr.envoy.gateways.${farm.gateway}.module
      top.self.modules.service.nix-grpc-store-farm
    ];
    # A scheduler admits the builders that its own rules name: one that the
    # gateway lets through beyond them would be refused here. Calls for a
    # dialled builder name its system, and the gateway finds the builder
    # among those of that system.
    assertions =
      lib.optionals (scheduler && certified) [
        {
          assertion = lib.subtractLists ([meshId] ++ farm.members) theirs.members == [];
          message = "${where}: the gateway has the members ${lib.concatStringsSep ", " (lib.subtractLists ([meshId] ++ farm.members) theirs.members)}, which farm.members lacks: this scheduler would refuse their builders.";
        }
        {
          assertion = lib.all admitted theirs.tunnel.names && lib.elem theirs.tunnel.spiffeId [null farm.tunnel.spiffeId];
          message = "${where}: the gateway takes tunnelled builders by names or a SPIFFE ID that farm.tunnel lacks: this scheduler would refuse them.";
        }
      ]
      ++ lib.optional (builder && !tunnelled) {
        assertion = lib.elem system theirs.systems;
        message = "${where}: calls reach this builder by its system, ${system}, and the gateway balances only ${lib.concatStringsSep ", " theirs.systems}: list ${system} in farm.systems of the service with the scheduler role.";
      };
    idr.nix-grpc-store-farm.${farm.name} = lib.mkMerge [
      {
        inherit (farm) spiffe nodesPort;
        tls.mesh.enable = cfg.tls.mesh.enable;
        # Without the files of a provider, whose paths are each service's own.
        memberAccess.${meshId} = builtins.hashString "sha256" (builtins.toJSON {
          inherit (cfg) anonymousRole networkTrust trustClients;
          accessRules = clientRules;
          oidc = lib.mapNullable (settings: settings // {providers = lib.mapAttrs (_: provider: removeAttrs provider (lib.attrNames oidcFiles)) settings.providers;}) cfg.oidc;
        });
        memberSpiffe = cfg.tls.mesh.spiffe;
        members = [meshId] ++ farm.members;
        tunnel = {
          inherit (farm.tunnel) names;
          spiffeId = lib.mkIf (farm.tunnel.spiffeId != null) farm.tunnel.spiffeId;
        };
      }
      # The scheduler's service describes the farm.
      (lib.mkIf scheduler {
        scheduler = {
          id = meshId;
          inherit (listening) port;
        };
        inherit (farm) domains meshClients;
        inherit (config.idr.envoy.gateways.${farm.gateway}.ingress) routes;
        systems =
          if farm.systems == null
          then [system]
          else farm.systems;
      })
    ];
  };
  # Every flag that an option here sets, whether or not it is set now, and
  # those that a mesh workload cannot have.
  owned = [
    "--listen"
    "--proxy-socket"
    "--proxy-store"
    "--role"
    "--log-level"
    "--min-free"
    "--tls-cert"
    "--tls-key"
    "--client-ca"
    "--client-spiffe-bundles"
    "--allow"
    "--trust-clients"
    "--allow-anonymous"
    "--trusted-proxy"
    "--oidc-config"
    "--worker-name"
    "--metrics-listen"
    "--extra-system"
    "--max-jobs"
    "--lookup-threads"
    "--scheduler"
    "--scheduler-token-file"
    "--advertise"
    "--tunnel"
    "--tunnel-count"
    "--niks3"
    "--niks3-push"
    "--niks3-token-file"
    "--niks3-client-cert"
    "--niks3-client-key"
    "--sandbox"
    "--sandbox-write"
    "--idle-timeout"
  ];
  refused = lib.filter (argument: lib.elem (lib.head (lib.splitString "=" argument)) owned) cfg.extraFlags;

  settings = {
    program = lib.head command;
    arguments = lib.tail command;
    advertise =
      if advertiseMesh
      then listening.port
      else null;
    nameWorker = mesh.enable && cfg.workerName == null;
    # The balancer's authority: a builder reads it only when it starts, to
    # reach the scheduler through the balancer, and every member needs it in
    # its bundle map to know the balancer.
    trusts = lib.optional certified "/run/idr-mesh/trust/${gatewayId}/ca.pem";
  };
  launch = pkgs.writers.writeNu "nix-grpc-store-launch" (builtins.readFile ./launch.nu);
  stop = pkgs.writers.writeNu "nix-grpc-store-stop" (builtins.readFile ./stop.nu);
  metricsUrl = "http://${endpoints.scrape}/metrics";

  # The daemon answers gRPC health checks before it asks who calls. The
  # probe runs in the workload, against its own listener, so it verifies no
  # name: what it tells is that the daemon serves, and takes new work.
  probe =
    [
      (lib.getExe pkgs.grpc-health-probe)
      "-addr=${endpoints.probe}"
      "-connect-timeout=1s"
      "-rpc-timeout=1s"
    ]
    ++ lib.optionals tls ["-tls" "-tls-no-verify"];

  supported = lib.versionAtLeast cfg.package.version "1.0.0" && lib.versionOlder cfg.package.version "2";
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (lib.modules.importApply ./ingress.nix top)
    (lib.modules.importApply ./egress.nix top)
  ];

  options.idr.nix-grpc-store = import ./options.nix {
    inherit top lib packages;
    user = instance;
    inherit farmModule;
  };

  config = lib.mkMerge [
    {
      assertions = let
        check = assertion: message: {
          inherit assertion;
          message = "idr.nix-grpc-store of service ${unit}: ${message}";
        };
      in
        [
          (check supported "its package is nix-grpc-store ${cfg.package.version}; idr supports 1.x.")
          (check (!lib.elem config.idr.network.namespace ["root" "physical"]) "set idr.mesh.id or use idr.network.join to run in a private network namespace.")
          (check (mesh.enable || (cfg.farm == null && !cfg.tls.mesh.enable && cfg.ingress.gateways == [] && cfg.egress == null)) "farm, tls.mesh.enable, ingress.gateways and egress require an enabled mesh ID.")
          (check (!mesh.enable || cfg.workerName != null || mesh.instanceName != null) "set workerName or idr.mesh.instanceName.")
          (check (cfg.backend.daemon == null || nixDaemon != null) "backend.daemon names ${toString cfg.backend.daemon}, which is no service of this machine with modules.service.nix-daemon, or the machine lacks modules.nixos.nix-grpc-store.")
          (check (cfg.backend.daemon == null || managed) "backend.daemon names a nix-daemon of idr's, and proxySocket another's: set one of them.")
          (check (tls || !published) "its port is published without TLS: give it a certificate, with tls.certFile and tls.keyFile or tls.mesh.enable, or leave the port to the mesh and to ingress.gateways.")
          (check (!cfg.tls.mesh.enable || (cfg.tls.certFile == null && cfg.tls.keyFile == null)) "tls.mesh.enable gives the certificate; leave tls.certFile and tls.keyFile out.")
          (check (cfg.tls.mesh.enable || (cfg.tls.certFile == null) == (cfg.tls.keyFile == null)) "tls.certFile and tls.keyFile go together.")
          (check (!exposed "tls-key") "tls.keyFile would be in the Nix store; give it as a runtime secret, or as a string path outside the store.")
          (check (cfg.tls.clientCaFile == null || cfg.tls.clientSpiffeBundlesFile == null) "tls.clientCaFile and tls.clientSpiffeBundlesFile exclude each other: the daemon verifies callers against one of them.")
          (check (cfg.farm == null || cfg.tls.clientCaFile == null) "a farm's member tells its gateway by its SPIFFE ID, which tls.clientCaFile cannot verify; the gateway verifies callers' certificates.")
          (check (!verifiesClients || tls) "tls.clientCaFile and tls.clientSpiffeBundlesFile need a certificate.")
          (check (authenticates != cfg.networkTrust) (
            if cfg.networkTrust
            then "networkTrust is for a daemon that tells no callers apart; it has tls.clientCaFile, tls.clientSpiffeBundlesFile, tls.mesh.enable or oidc."
            else "nothing tells its callers apart, so each would have write access: set tls.clientCaFile, tls.clientSpiffeBundlesFile, tls.mesh.enable or oidc, or networkTrust for peers that are all trusted alike."
          ))
          (check (!cfg.networkTrust || !published) "networkTrust and a published port exclude each other: every machine that reaches the port would have write access.")
          (check (lib.length (lib.attrNames priorities) == lib.length enabledRules) "enabled accessRules need distinct priorities. The first matching rule determines access.")
          (check (cfg.accessRules == {} || enabledRules != []) "disabling every access rule would give all verified clients write or trusted access. To use that default, set accessRules = lib.mkForce {}.")
          (check (authenticates || (clientRules == [] && cfg.anonymousRole == null)) "accessRules and anonymousRole need tls.clientCaFile, tls.clientSpiffeBundlesFile, tls.mesh.enable or oidc.")
          (check (cfg.trustedProxies == [] || verifiesClients) "trustedProxies needs tls.clientCaFile or tls.clientSpiffeBundlesFile: a proxy is told by its certificate.")
          (check (cfg.ingress.gateways == [] || cfg.ingress.domains != []) "ingress.gateways needs ingress.domains, the host names that the gateways serve the store under.")
          (check (cfg.ingress.gateways == [] || !tls) "ingress.gateways reach the daemon without TLS in the mesh: leave its certificate out, or declare the gateway's cluster and routes yourself.")
          (check (cfg.ingress.gateways == [] || !cfg.networkTrust) "networkTrust and ingress.gateways exclude each other: everyone who reaches a gateway would have write access.")
          (check (!cfg.networkTrust || cfg.farm == null || cfg.farm.domains == []) "networkTrust and farm.domains exclude each other: no node would verify a client's token, so everyone who reaches the gateway with any bearer token would be trusted. Tell clients by oidc, or leave farm.domains out and let mesh services use the farm through farm.meshClients.")
          (check (cfg.ingress.gateways == [] || cfg.farm == null) "a farm's member is served by the farm's gateway, with farm.domains, not by ingress.gateways.")
          (check (builder || schedulerAddress == null) "scheduler is for a builder.")
          (check (scheduler || schedulerAddress != null) "a builder without the scheduler role needs scheduler or a farm.")
          (check (cfg.schedulerTokenFile == null || (schedulerAddress != null && !(lib.hasPrefix "http://" schedulerAddress))) "schedulerTokenFile needs a scheduler reached with TLS.")
          (check (!exposed "scheduler-token") "schedulerTokenFile would be in the Nix store; give it as a runtime secret.")
          (check (!tunnelled || (builder && tls)) "tunnel.balancers needs the builder role and a certificate.")
          (check (!tunnelled || cfg.advertise == null) "tunnel.balancers and advertise exclude each other: a tunnelled builder is reached by its certificate's name and workerName.")
          (check (!tunnelled || schedulerAddress != null) "a tunnelled builder needs scheduler.")
          (check (!tunnelled || !cfg.networkTrust) "tunnel.balancers and networkTrust exclude each other: the gateway forwards to a tunnelled builder everyone who calls the farm, whatever their token. Tell them apart by oidc, or by certificates with the gateway in trustedProxies.")
          (check (!tunnelled || !verifiesClients || cfg.trustedProxies != [] || clientRules != []) "a tunnelled builder that verifies certificates needs the gateway in trustedProxies, or accessRules: otherwise the gateway's own certificate is the caller, whose role everyone it forwards would have.")
          (check (!tunnelled || cfg.workerName == null || builtins.match "[A-Za-z0-9._/-]{1,253}" cfg.workerName != null) "workerName of a tunnelled builder consists of letters, digits and -._/, as the tunnel protocol carries it.")
          (check (cfg.advertise == null || builder) "advertise is for a builder.")
          (check (builder || (cfg.maxJobs == null && cfg.extraSystems == [])) "maxJobs and extraSystems are for a builder.")
          (check (scheduler || cfg.lookupThreads == null) "lookupThreads is for a scheduler.")
          (check ((cfg.farm == null && cfg.ingress.gateways == []) || !(lib.elem listening.host ["::1" "localhost"] || builtins.match "[0-9.]+" listening.host != null)) "a farm's member, or a store behind ingress.gateways, listens where its gateway connects, on its mesh IPv6 address: listen takes [::] or that address, not ${listening.host}.")
          (check (cfg.farm == null || cfg.tls.certFile == null) "a farm's member has the mesh's certificate, with tls.mesh.enable, or none: its gateway verifies no other.")
          (check (cfg.farm == null || scheduler || (cfg.farm.domains == [] && cfg.farm.systems == null && cfg.farm.meshClients.port == null && cfg.farm.meshClients.services == [])) "farm.domains, farm.systems and farm.meshClients describe the farm to its gateway, which takes them from the service with the scheduler role.")
          (check (!plain || (clientRules == [] && cfg.anonymousRole == null)) "a farm's member without tls.mesh.enable sees no certificate, and takes a caller without a token for the farm's own, trusted: accessRules and anonymousRole have no place there. Tell clients by oidc, or set tls.mesh.enable.")
          (check (!plain || cfg.oidc != null || cfg.trustClients) "a farm's member without tls.mesh.enable and oidc tells no callers apart, and its builders need trusted: set networkTrust and trustClients to give every caller of the farm that role, without farm.domains, or tell clients by oidc.")
          (check (!plain || proxyGrants == []) "a farm member without tls.mesh.enable trusts tokenless callers. A socket proxy targeting its port can bypass its gateway.")
          (check (!plain || localGrants == []) "a farm member without tls.mesh.enable trusts tokenless callers. Local inbound grants from ${lib.concatStringsSep ", " localGrants} bypass its gateway.")
          (check (!plain || opened == []) "a farm's member without tls.mesh.enable takes a caller without a token for one of the farm's own, trusted, so only its gateway may reach its port; idr.mesh.peers ${lib.concatStringsSep ", " opened} open it to others. Let mesh services use the farm through farm.meshClients, or set tls.mesh.enable.")
          (check (cfg.farm == null || cfg.niks3 != null) "a farm's member needs niks3, through which the farm shares outputs and picks its scheduler.")
          (check (refused == []) "extraFlags sets ${lib.concatStringsSep ", " refused}, which idr's options set; --idle-timeout has no option, as a mesh workload stays registered while it runs.")
        ]
        ++ lib.optionals (cfg.niks3 != null) [
          (check (lib.versionAtLeast cfg.niks3.package.version "1.18.0") "niks3.package is niks3 ${cfg.niks3.package.version}; nix-grpc-store ${cfg.package.version} needs 1.18.0 or newer.")
          (check ((cfg.niks3.clientCertFile == null) == (cfg.niks3.clientKeyFile == null)) "niks3.clientCertFile and niks3.clientKeyFile go together.")
          (check (!(lib.any (flag: let name = builtins.match "-+([^=]*).*" flag; in name != null && lib.elem (lib.head name) ["auth-token" "auth-token-path" "server-url" "stdin" "client-cert" "client-key" "debug" "pin"]) cfg.niks3.pushFlags)) "niks3.pushFlags sets the server, the input or a credential's file of niks3 push, which niks3.url, niks3.tokenFile and niks3.clientCertFile set, or a token, which would be in the store and in its arguments; --debug, which logs its token; or --pin, which niks3 push does not take with --stdin. --auth-token-script gives uploads a token of their own.")
          (check (!(lib.any exposed ["niks3-token" "niks3-client-key" "niks3-netrc"]) && (cacheCredentials == null || !inStore (toString cacheCredentials.password.path))) "niks3.tokenFile, niks3.clientKeyFile, niks3.netrcFile and niks3.cacheCredentials.password must be runtime secrets, not files in the Nix store.")
          (check (cacheCredentials == null || cfg.niks3.netrcFile == null) "niks3.cacheCredentials make the netrcFile; set one of them.")
          (check (cacheCredentials == null || cacheHost != null) "niks3.cacheCredentials are for the host of niks3.cacheUrl, which needs an http or https URL.")
        ]
        ++ lib.optionals (cfg.oidc != null) (lib.mapAttrsToList (name: _: check (!exposed (oidcSecret name "bearer_token_file")) "oidc.providers.${name}.bearer_token_file would be in the Nix store; give it as a runtime secret or as a string path that the machine keeps.") cfg.oidc.providers)
        ++ oidc.assertions;

      warnings =
        lib.optional (cfg.niks3 != null && !(lib.versionAtLeast cfg.niks3.package.version "1.19.0")) "idr.nix-grpc-store of service ${unit}: niks3 ${cfg.niks3.package.version} does not keep the logs of failed builds in the cache; they stay with the builder. niks3 1.19.0 does."
        ++ oidc.warnings;

      idr.nix-grpc-store = {
        endpoints = endpoints // {health = probe;};
        inherit netrc;
        proxySocket = lib.mkDefault (
          if isolated
          then nixDaemon.socket
          else machineSocket
        );
        backend = {
          trusted = builder || grantsTrusted;
          inherit managed;
          store = backendStore;
          netrc = backendNetrc;
          units = lib.mkDefault (
            if !managed
            then []
            else if isolated
            then [nixDaemon.socketUnit]
            else ["nix-daemon.socket"]
          );
          nixConfDir = lib.mkDefault (
            if managed && isolated
            then nixDaemon.nixConfDir
            else null
          );
        };
        stopTimeout = lib.mkDefault (
          if builder
          then 86400
          else 30
        );
      };

      idr.secrets-used = lib.attrValues secrets ++ lib.optional (cacheCredentials != null) cacheCredentials.password;
      # Nix reads the file at each download, so a changed password needs no
      # restart. curl takes a quoted password, which may hold spaces; a line
      # end of the secret's file is no part of it.
      idr.secrets = lib.mkIf (cacheCredentials != null) {
        niks3-netrc = {
          secrets.PASSWORD = cacheCredentials.password;
          exec = pkgs.writers.writeNu "niks3-netrc" ''
            let password = $env.PASSWORD | str trim --right --char "\n" | str trim --right --char "\r" | str replace --all '\' '\\' | str replace --all '"' '\"'
            ${builtins.toJSON "machine ${toString cacheHost} login ${cacheCredentials.user} password \""} + $password + "\""
          '';
        };
      };
      # niks3's upload client lives as long as the daemon and reads its
      # certificate only when it starts.
      idr.secrets-restarts = lib.unique (map (name: secrets.${name}.restartTarget) (lib.filter (name: secrets ? ${name}) ["niks3-client-certificate" "niks3-client-key"]));

      # The farm's gateway is this service's gateway too: its entry gives
      # the two their peering.
      idr.envoy.gateways = lib.mkIf (mesh.enable && cfg.farm != null) {
        ${cfg.farm.gateway}.ingress.chain = lib.mkIf (cfg.farm.domains != []) {
          # Uploads keep their speed, without changing the listener for others.
          serverNames = cfg.farm.domains;
          connectionManager.http2_protocol_options = import ./windows.nix;
        };
      };
      idr.network.restartOnAddressChange = lib.mkDefault advertiseMesh;
      idr.mesh = lib.mkIf mesh.enable {
        instanceName = lib.mkIf (cfg.workerName == null) (lib.mkDefault {generate = true;});
        # The daemon follows its certificate's file by itself.
        tls.onRenew = lib.mkIf cfg.tls.mesh.enable (lib.mkDefault "none");
        tls.certificates = lib.mkIf cfg.tls.mesh.enable {
          nix-grpc-store = {
            names = [meshName] ++ cfg.tls.mesh.names;
            inherit (cfg.tls.mesh) spiffe;
          };
        };
        # Withdrawn from new work, the daemon gives no health: peers and
        # the mesh's own restarts follow it.
        healthChecks.grpc = {
          exec = probe;
          timeoutSeconds = lib.mkDefault 3;
        };
        # A restart takes its turn among the service's instances. The
        # daemon withdraws by itself when it is told to stop, so the mesh
        # waits for nothing first; a deployment does not wait for a builder,
        # whose stop may take all of stopTimeout.
        rolling = {
          enable = lib.mkDefault true;
          drainSeconds = lib.mkDefault 0;
          wait = lib.mkIf builder (lib.mkDefault 0);
          admissionTimeoutSeconds = lib.mkDefault (lib.max 480 (8 * cfg.stopTimeout));
        };
        peers = lib.mkIf (cfg.farm != null) {
          ${gatewayId} = {
            # The gateway's certificates, and its identity among callers.
            trust = lib.mkIf certified ["ca"];
            inbound.grpc = {
              proto = "tcp";
              inherit (listening) port;
            };
          };
        };
      };

      configData =
        {"nix-grpc-store.json".text = builtins.toJSON settings;}
        # The workload reads the cache with its own netrc file, in the
        # nix.conf of NIX_CONF_DIR. Nix sends a nix-daemon only the settings
        # that it reads after that file (loadConfFile, RemoteStore::setOptions),
        # as from NIX_CONFIG: a daemon that trusts the workload would take
        # this path in place of its own, and may not read the file.
        // lib.optionalAttrs (netrc != null) {
          "nix.conf".text = ''
            include ${
              if cfg.backend.nixConfDir != null
              then cfg.backend.nixConfDir
              else "/etc/nix"
            }/nix.conf
            netrc-file = ${netrc}
          '';
        };

      # The settings by their store path: a change restarts the daemon, which
      # reads its access rules and providers only when it starts.
      process.argv = [launch config.configData."nix-grpc-store.json".source];
      notificationProtocol.systemd = true;

      idr.slice.settings = {
        CPUWeight = lib.mkDefault 1000;
        MemoryMax = lib.mkDefault "2G";
      };
      systemd.service = {
        description = "nix-grpc-daemon ${unit}";
        # The secrets are in place before any service starts, and the daemon
        # reads a changed one again, except niks3's client certificate, for
        # which idr.secrets-restarts restarts it. Ordered after the secrets'
        # restart targets, it would hold their restarts, and a deployment
        # with them, while a builder drains.
        wants = cfg.backend.units;
        after = cfg.backend.units;
        # Nix reads its configuration when the daemon starts.
        restartTriggers = cfg.backend.nixConfFiles ++ lib.optional (netrc != null) config.configData."nix.conf".source;
        # niks3's client asks Nix for the paths that it uploads.
        path = lib.optional (cfg.niks3 != null) pkgs.nix;
        environment =
          {
            # Uploads are kept here until they are imported: on disk, not
            # in a temporary file system in memory.
            TMPDIR = spool;
            # gRPC's own resolver gives up on a name server that refuses a
            # name, as the mesh's does for names outside it.
            GRPC_DNS_RESOLVER = "native";
          }
          # niks3's client, which asks `nix` for the paths that it uploads,
          # reaches the same nix-daemon as the daemon's own calls and builds.
          // lib.optionalAttrs (cfg.proxySocket != machineSocket) {
            # Systemd expands percent specifiers in Environment=.
            NIX_REMOTE = lib.replaceStrings ["%"] ["%%"] backendStore;
          }
          # The systems, features, jobs, substituters and keys that the
          # daemon offers and trusts are those of this configuration.
          // lib.optionalAttrs (cfg.backend.nixConfDir != null || netrc != null) {
            NIX_CONF_DIR =
              if netrc != null
              then dirOf config.configData."nix.conf".path
              else cfg.backend.nixConfDir;
          };
        serviceConfig =
          {
            User = instance;
            SupplementaryGroups = lib.unique (map (secret: secret.group) (lib.attrValues secrets)) ++ lib.optional (isolated && managed) nixDaemon.group;
            CacheDirectory = instance;
            CacheDirectoryMode = "0700";
            WatchdogSec = 30;
            # Told to stop, the daemon takes no new builds and ends once those
            # that clients came for are published; niks3's client lives on
            # meanwhile. When the time is up it is told again, which cancels.
            KillMode = "mixed";
            # $MAINPID last: it is empty when the daemon has ended already.
            ExecStop = "${stop} ${toString cfg.stopTimeout} ${
              if cfg.metricsListen != null
              then metricsUrl
              else "-"
            } $MAINPID";
            TimeoutStopSec = cfg.stopTimeout + 60;
            LimitNOFILE = lib.mkDefault 65536;
            ReadWritePaths = map toString cfg.sandbox.writePaths;
          }
          // lib.optionalAttrs (listening.port < 1024 || (metrics != null && metrics.port < 1024)) {
            AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
          };
      };

      idr.telemetry.metrics.nix-grpc-store = lib.mkIf (metricsAddress != null) {
        format = "prometheus";
        tcp = {
          address = metricsAddress;
          inherit (metrics) port;
          interval = "15s";
        };
      };
      # A ruler takes a group of one name only if every machine with the
      # service declares it alike. Machines may differ in roles and cache, so
      # each group has the rules of one condition.
      idr.telemetry.alerts = lib.mkIf (metricsAddress != null) (let
        own = ''source=${builtins.toJSON unit},endpoint="nix-grpc-store"'';
      in {
        idr-nix-grpc-store-builder = lib.mkIf builder (alertGroup {
          IdrNixGrpcBuilderUnavailable = {
            # Without `stopping`, which a builder reports while it drains.
            expr = either "reason" ''=~"low_disk|local_daemon"'' (_: selector: "nix_grpc_unavailable{${own},${selector}} > 0");
            for = "5m";
            annotations.summary = "Builder {{ $labels.source }} on {{ $labels.machine }} takes no builds ({{ or $labels.exported_reason $labels.reason }}).";
          };
        });
        # Only a builder with a cache publishes.
        idr-nix-grpc-store-cache = lib.mkIf (builder && cfg.niks3 != null) (alertGroup {
          IdrNixGrpcPublishFailed = {
            # The counter appears with its first failure, which increase() does
            # not count: successful scrapes before it then lack the counter. One
            # that was there when monitoring began, or before an outage, tells
            # of no new failure. The offset waits for all samples of a scrape,
            # which can reach the ruler apart. `label` is the daemon's own; `up`
            # has the counter's other labels.
            expr = either "kind" ''="publish_failed"'' (label: selector: let
              counter = "nix_grpc_events_total{${own},${selector}}";
            in ''
              increase(${counter}[15m]) > 0
              or (
                ${counter} > 0
                and count_over_time(${counter}[15m] offset 1m)
                  < ignoring (${label}) group_left ()
                  sum_over_time(up{${own},${label}=""}[15m] offset 1m)
              )
            '');
            annotations.summary = "Builder {{ $labels.source }} on {{ $labels.machine }} failed to publish outputs to the cache in the last 15 minutes.";
          };
        });
        idr-nix-grpc-store-scheduler = lib.mkIf scheduler (alertGroup {
          IdrNixGrpcBuildUnplaceable = {
            # A scheduler that lost the lead can keep reporting its last builds.
            expr = ''
              (${either "kind" ''="unplaceable"'' (_: selector: "nix_grpc_sched_system{${own},${selector}} > 0")})
              and on (machine, source, endpoint)
              (${either "kind" ''="leader"'' (_: selector: "nix_grpc_sched{${own},${selector}} == 1")})
            '';
            for = "1m";
            annotations.summary = "Scheduler {{ $labels.source }} on {{ $labels.machine }} has builds that no builder can take, for system {{ or $labels.exported_system $labels.system }} with {{ with or $labels.exported_features $labels.features }}features {{ . }}{{ else }}no extra features{{ end }}.";
          };
        });
      });
    }
    (lib.mkIf (monitoredFarm != null) {
      idr.telemetry = {
        labels.idr_nix_grpc_farm = monitoredFarm;
        # Services of one name can be schedulers of different farms, so the
        # group has the farm's name.
        alerts."idr-nix-grpc-store-farm-${gatewayId}-${cfg.farm.name}" = alertGroup {
          IdrNixGrpcFarmSchedulerMissing = {
            # Any service of the farm can lead, so no source is selected. Every
            # scheduler's service declares this same alert, with the same
            # labels, which Alertmanager takes for one. The range bounds how
            # long the last sample of a collector that died counts: without a
            # staleness marker, an instant selector returns it for 5 minutes.
            expr = "absent(${either "kind" ''="leader"'' (_: selector: ''last_over_time(nix_grpc_sched{endpoint="nix-grpc-store",idr_nix_grpc_farm=${builtins.toJSON monitoredFarm},${selector}}[1m]) == 1'')})";
            for = "5m";
            labels.idr_nix_grpc_farm = monitoredFarm;
            annotations.summary = "Nix farm ${cfg.farm.name} on gateway ${gatewayId} has no active scheduler.";
          };
        };
      };
    })
  ];
}
