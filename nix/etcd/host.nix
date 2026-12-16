# A member in a network namespace of its own, independent of the mesh.
{
  top,
  lib,
  pkgs,
  config,
}: let
  inherit (lib) types mkOption;
  secret = top.idr-lib.types.secret;
  inherit (import ./host-names.nix {inherit top;}) address peerURL membershipPort tlsState tlsGroup tlsUnit serves;
  cfg = config.idr.etcd;
  metrics = import ./metrics.nix lib;
  turn = import ./turn.nix {inherit top;};
  unit = config.systemd.unitName;
  name = "${cfg.cluster}@${cfg.name}";
  label = types.strMatching "[A-Za-z0-9_.-]+";
  memberAddress = address cfg.ipv6Prefix cfg.cluster;
  inherit (serves cfg) https http;
  coordinator = cfg.membershipCoordinator;
  automatic = coordinator != null && cfg.initialClusterState == "existing";
  joining = automatic && coordinator != cfg.name;
  node = pkgs.writers.writeNu "idr-etcd-join" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.coreutils pkgs.netcat])];
  } (builtins.readFile ./membership.nu);
  metricsURL = metrics.local cfg;
  membership = import ./membership.nix {
    inherit top lib unit node parameters cfg;
  };
  checked = cfg.peers != {} && metricsURL != "";
  admissionWait = "idr-etcd-join-${top.idr-lib.shortHash 16 unit}";
  parameters = config.configData."membership.json".path;
  initialCluster = lib.concatStringsSep "," (
    ["${cfg.name}=${peerURL cfg.address}"]
    ++ lib.mapAttrsToList (name: peer: "${name}=${peerURL peer.address}") cfg.peers
  );
  issuing = cfg.ca != null;
  files = lib.filter (file: file != null) [cfg.cert cfg.certKey];
  # etcd reopens the served files at each handshake.
  targets =
    if issuing
    then ["${tlsUnit name}.service"]
    else lib.unique (map (file: file.restartTarget) files);
in {
  options = {
    cluster = mkOption {
      type = label;
      description = "Cluster name of a host member, used by the machine's WireGuard peers and RBAC controller.";
    };
    name = mkOption {
      type = label;
      description = "Persistent name of a host member within the cluster.";
    };
    ca = mkOption {
      type = types.nullOr types.raw;
      default = null;
      example = lib.literalExpression ''top.config.idr.secrets."etcd-<id>".certificate'';
      description = ''
        The signing authority for daily local issuance. A generated authority
        supplies its own cross-certificates. To keep the signing key off the
        member, leave this unset and provide `cert` and `certKey`.
      '';
    };
    certDays = mkOption {
      type = top.idr-lib.types.atLeast 3;
      default = 7;
      description = "Days for which a certificate that the member issues with `ca` is valid. In the issuing project the public trust bundle keeps prior authorities for at least this many days plus three days.";
    };
    crossCertificates = mkOption {
      type = types.ints.positive;
      default = 4;
      description = ''
        How many authorities back to cross-sign with a bare authority
        file. For a generated CA, set `generate.ca.crossCertificates`
        on the issuer instead.
      '';
    };
    cert = mkOption {
      type = types.nullOr secret;
      default = null;
      description = "HTTPS certificate chain of a host member in PEM format, without `ca`.";
    };
    certKey = mkOption {
      type = types.nullOr secret;
      default = null;
      description = "HTTPS private key of a host member in PEM format, without `ca`.";
    };
    publicHostname = mkOption {
      type = types.str;
      description = "Advertised HTTPS hostname of a host member, matching its certificate.";
    };
    publicPort = mkOption {
      type = types.port;
      default = 2379;
      description = "HTTPS port of a host member. Members on one machine need distinct ports.";
    };
    allowedIPs = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "IPv4 or IPv6 client addresses or CIDR ranges that may reach a host member's HTTPS port from outside the machine.";
    };
    awaitAuthentication = mkOption {
      type = types.bool;
      default = false;
      defaultText = lib.literalMD "enabled with a membership coordinator or an RBAC controller for this cluster on this machine";
      description = ''
        Whether the private HTTP port of a host member refuses clients
        until the cluster has authentication, before which a client
        needs no password to administer it. Set it on members whose
        cluster has its RBAC controller on another machine.
      '';
    };
    ipv6Prefix = mkOption {
      type = types.str;
      internal = true;
      readOnly = true;
      description = "Prefix supplied by the machine's etcd private network.";
    };
    address = mkOption {
      internal = true;
      readOnly = true;
      type = types.str;
      default = memberAddress cfg.name;
      defaultText = "IPv6 address derived from the cluster and member names.";
      description = "Address of a host member, which also identifies it to its peers.";
    };
    membershipCoordinator = mkOption {
      type = types.nullOr label // {emptyValue = {};};
      description = "For an existing cluster of host members, the name of the voter running the RBAC controller for automatic expansion, or null for manual membership. Required with `peers` but unused during bootstrap.";
    };
    peers = mkOption {
      default = {};
      type = types.attrsOf (types.submodule ({name, ...}: {
        options.address = mkOption {
          internal = true;
          readOnly = true;
          type = types.str;
          default = memberAddress name;
          defaultText = "IPv6 address derived from the cluster and peer names.";
          description = "Address of the peer.";
        };
      }));
      description = "Other host members in the initial cluster, keyed by member name.";
    };
  };

  owned = {
    inherit (cfg) name;
    data-dir = "/var/lib/${unit}";
    cert-file =
      if issuing
      then "${tlsState name}/served/cert.pem"
      else if https
      then toString cfg.cert.path
      else null;
    key-file =
      if issuing
      then "${tlsState name}/served/key.pem"
      else if https
      then toString cfg.certKey.path
      else null;
    initial-cluster =
      if automatic
      then null
      else initialCluster;
    initial-cluster-state = cfg.initialClusterState;
    initial-advertise-peer-urls = peerURL cfg.address;
    listen-peer-urls = peerURL "::";
    listen-client-urls = lib.concatStringsSep "," (
      lib.optional https "https://[::]:${toString cfg.publicPort}"
      ++ lib.optional http "http://[::]:${toString cfg.clientPort}"
    );
    # Clients that follow the member list reach only one kind of endpoint, and
    # HTTPS clients have no way to the private one.
    advertise-client-urls =
      if https
      then "https://${top.idr-lib.normalizeHost cfg.publicHostname}:${toString cfg.publicPort}"
      else "http://${top.idr-lib.normalizeHost cfg.address}:${toString cfg.clientPort}";
  };
  serviceType =
    if checked
    then "exec"
    else "notify";
  launcher = lib.optionals automatic [node "join" parameters];
  groups = lib.optional issuing (tlsGroup name) ++ map (secret: secret.group) files;

  config = {
    idr.mesh.enable = false;
    # The mesh compares two keys per replica that a restart relies on. etcd
    # allows 128 by default, and its request size is the limit from here on.
    idr.etcd.settings.max-txn-ops = lib.mkDefault 10000;
    idr.etcd.settings.listen-metrics-urls = lib.mkIf (cfg.peers != {} || config.idr.telemetry.collecting) (lib.mkDefault (metrics.default [cfg.clientPort cfg.publicPort]));
    idr.etcd.initialClusterState = lib.mkOptionDefault "new";
    idr.etcd.membershipCoordinator = lib.mkIf (cfg.peers == {}) (lib.mkOptionDefault null);
    assertions = [
      {
        assertion = (config.idr.dataDirs.default or null) != null;
        message = "etcd ${unit} needs persistent storage in idr.dataDirs.default.path.";
      }
      {
        assertion = !joining || cfg.peers ? ${coordinator};
        message = "etcd ${unit}: the membership coordinator must be this member or one of its peers.";
      }
      {
        assertion =
          if issuing
          then files == []
          else lib.length files != 1;
        message = "etcd ${unit} takes either ca, or cert and certKey together, or none of them for plain HTTP in its private namespace.";
      }
      {
        assertion = https || cfg.allowedIPs == [];
        message = "etcd ${unit}: allowedIPs publishes the HTTPS port, which needs ca, or cert and certKey.";
      }
      {
        assertion = !(https && http) || cfg.clientPort != cfg.publicPort;
        message = "etcd ${unit} serves both HTTPS and private HTTP clients. Give idr.etcd.publicPort and idr.etcd.clientPort distinct ports.";
      }
    ];
    idr.secrets-used = files ++ lib.optional issuing cfg.ca.caKey;
    # Moving admission between voters must leave every member's unit unchanged.
    configData = lib.mkIf automatic {
      "membership.json".text = builtins.toJSON {
        version = 1;
        inherit initialCluster;
        coordinator = cfg.peers.${coordinator}.address or null;
        port = membershipPort;
      };
    };
    idr.network.units = lib.optional joining "promote" ++ lib.optional checked "turn";
    systemd.services = lib.mkMerge [
      (lib.mkIf joining {promote = membership.promote "confirm-join" [];})
      (lib.mkIf checked {
        turn = turn.member {
          inherit pkgs unit metricsURL;
          instance = cfg;
        };
      })
    ];
    systemd.service = {
      description = "etcd member ${name}";
      environment.IDR_ETCD_JOIN_WAIT = lib.mkIf (automatic && checked) "/run/${admissionWait}";
      # Keep quorum available until the switch can start the replacement.
      stopIfChanged = false;
      wants = targets;
      after = targets;
      # Data beside the directory that is mounted would go unused, and the
      # empty member would bootstrap another cluster with the same token.
      unitConfig.AssertPathExists = ["!${lib.replaceStrings ["%"] ["%%"] (toString config.idr.dataDirs.default.path)}/member"];
      serviceConfig = {
        AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
        RuntimeDirectory = lib.optional (automatic && checked) admissionWait;
        User = lib.mkIf automatic membership.user;
        ExecStartPost = lib.optional checked "${node} startup ${metricsURL}";
      };
    };
  };
}
