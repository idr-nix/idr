top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) types mkOption;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  member = import ./member.nix {inherit top lib pkgs;};
  unit = config.systemd.unitName;
  cfg = config.idr.etcd;
  mesh = config.idr.mesh;
  automatic = cfg.initialMembers != null;
  clustered = automatic || lib.length cfg.members > 1;
  name =
    if lib.isString mesh.instanceName
    then mesh.instanceName
    else "";
  host = label: "${label}.${mesh.id}.mesh";
  scheme = prefix:
    if cfg.settings ? "${prefix}cert-file" || (cfg.settings."${prefix}auto-tls" or false) == true
    then "https"
    else "http";
  peer = address: "${scheme "peer-"}://${address}:${toString cfg.peerPort}";
  client = address: "${scheme ""}://${address}:${toString cfg.clientPort}";
  dataDir = config.idr.dataDirs.default.path or null;
  enrollment = "etcd-members";
  auth = cfg.membership;
  secrets = lib.filter top.idr-lib.isSecret [auth.password auth.cacert auth.cert auth.key];
  file = value:
    if top.idr-lib.isSecret value
    then toString value.path
    else value;
  node = pkgs.writers.writeNu "idr-etcd-member" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.coreutils cfg.package])];
  } (builtins.readFile ./membership.nu);
  parameters = pkgs.writeText "etcd-${unit}-membership.json" (builtins.toJSON {
    inherit unit node;
    inherit (mesh) id;
    inherit (cfg) clientPort;
    directory = (import ../mesh/paths.nix {inherit lib;}).shared unit mesh;
    identity = "${toString dataDir}/etcd-member.json";
    inherit enrollment;
    cluster = {
      token = builtins.hashString "sha256" cfg.clusterToken;
      count = cfg.initialMembers;
      inherit (cfg) peerPort;
      scheme = scheme "peer-";
    };
    clientScheme = scheme "";
    inherit (auth) user;
    password = file auth.password;
    tls = lib.mapAttrs (_: file) (lib.filterAttrs (_: v: v != null) {
      ETCDCTL_CACERT = auth.cacert;
      ETCDCTL_CERT = auth.cert;
      ETCDCTL_KEY = auth.key;
    });
  });
  static = value:
    if automatic
    then null
    else value;
  # Membership survives address changes because etcd stores these URLs.
  owned = {
    name = static name;
    data-dir = "/var/lib/${unit}";
    initial-cluster = static (lib.concatMapStringsSep "," (label: "${label}=${peer (host label)}") cfg.members);
    initial-cluster-state = static cfg.initialClusterState;
    initial-advertise-peer-urls = static (peer (host name));
    listen-peer-urls = peer "[::]";
    listen-client-urls = client "[::]";
    advertise-client-urls = static (client (host name));
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.mesh
    (member.service {
      inherit owned;
      launcher = lib.optionals automatic [node "run" parameters];
    })
  ];

  options.idr.etcd =
    member.options
    // {
      # Explicit membership also needs an explicit bootstrap decision.
      initialClusterState = removeAttrs member.options.initialClusterState ["default"];
      package = lib.mkPackageOption pkgs "etcd" {};
      members = mkOption {
        type = types.listOf (types.strMatching "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?");
        default = [];
        description = "Mesh instance names of the initial etcd membership, including this member. Changing the list does not change live membership.";
      };
      initialMembers = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        example = 3;
        description = ''
          Number of named instances that bootstrap the cluster together.
          Additional instances join as learners and request promotion once
          started. Keep this count fixed. With null, set `members`,
          `initialClusterState` and the mesh instance name explicitly.
        '';
      };
      membership = {
        user = mkOption {
          type = types.nonEmptyStr;
          default = "root";
          description = "User for automatic etcd membership changes when a password is supplied.";
        };
        password = mkOption {
          type = types.nullOr top.idr-lib.types.secret;
          default = null;
          description = "Password for etcdctl when the application cluster requires authentication.";
        };
        cacert = mkOption {
          type = types.nullOr (types.either types.path top.idr-lib.types.secret);
          default = null;
          description = "CA certificate for etcdctl to verify members' HTTPS client endpoints.";
        };
        cert = mkOption {
          type = types.nullOr (types.either types.path top.idr-lib.types.secret);
          default = null;
          description = "Client certificate for automatic membership changes over mutual TLS.";
        };
        key = mkOption {
          type = types.nullOr top.idr-lib.types.secret;
          default = null;
          description = "Private key of the etcdctl client certificate.";
        };
      };
      peerPort = mkOption {
        type = types.port;
        default = 2380;
        description = "Peer port shared by the members.";
      };
      clientPort = mkOption {
        type = types.port;
        default = 2379;
        description = "Client port inside the workload.";
      };
    };

  config = {
    assertions = [
      {
        assertion = automatic || (lib.elem name cfg.members && lib.allUnique cfg.members);
        message = "etcd ${unit} needs an explicit idr.mesh.instanceName in idr.etcd.members and distinct member names.";
      }
      {
        assertion = !automatic || (cfg.members == [] && lib.isAttrs mesh.instanceName && dataDir != null && !mesh.singleton.enable && cfg.clusterToken != "");
        message = "etcd ${unit}: initialMembers requires a clusterToken, generated mesh names, independent instances and persistent idr.dataDirs.default.path. Leave members unset.";
      }
      {
        assertion = !automatic || ((auth.cert == null) == (auth.key == null) && ((cfg.settings.client-cert-auth or false) != true || auth.cert != null));
        message = "etcd ${unit}: supply membership.cert and membership.key together for client certificate authentication.";
      }
      {
        assertion = !clustered || (mesh.peers.${mesh.id}.psk or null) != null;
        message = "etcd ${unit} needs idr.mesh.peers.${mesh.id}.psk for communication between members.";
      }
      {
        assertion = cfg.clientPort != cfg.peerPort;
        message = "etcd ${unit} needs distinct peer and client ports.";
      }
    ];
    idr.etcd.initialClusterState = lib.mkIf automatic "existing";
    idr.secrets-used = lib.mkIf automatic secrets;
    idr.mesh = {
      instanceName = lib.mkIf automatic (lib.mkDefault {generate = true;});
      shared = lib.optional automatic enrollment;
      reloadOnShared = lib.mkIf automatic (lib.mkDefault false);
      # Raft streams can remain attached to the old local address long
      # after DNS has changed. Only the member that moved must reconnect.
      restartOnAddressChange = lib.mkDefault clustered;
      peers.${mesh.id} = lib.mkIf clustered {
        inbound =
          [
            {
              proto = "tcp";
              port = cfg.peerPort;
            }
          ]
          ++ lib.optional automatic {
            proto = "tcp";
            port = cfg.clientPort;
          };
      };
      healthChecks.ready =
        if scheme "" == "https"
        then {tcp.port = cfg.clientPort;}
        else {
          http = {
            port = cfg.clientPort;
            path = "/readyz";
          };
        };
      # The TCP probe alone would publish an HTTPS learner before promotion.
      healthChecks.voter = lib.mkIf (automatic && scheme "" == "https") {
        exec = [(lib.getExe' pkgs.coreutils "test") "!" "-e" "${owned.data-dir}/idr-learner.json"];
      };
      rolling.enable = lib.mkDefault clustered;
    };
    idr.stateDirectories.default = "/var/lib/private/${unit}";
    systemd.service = {
      description = "etcd mesh member ${
        if automatic
        then unit
        else name
      }";
      serviceConfig = lib.mkIf automatic {
        SupplementaryGroups = map (secret: secret.group) secrets;
        ExecStartPre = ["+${node} enroll ${parameters}"];
        ExecStartPost = lib.mkBefore ["${node} promote ${parameters}" "+${node} confirm ${parameters}"];
        TimeoutStartSec = lib.mkForce "infinity";
      };
    };
  };
}
