top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) types mkOption;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  member = import ./member.nix {inherit top lib pkgs;};
  inherit (import ./host.nix {inherit top lib pkgs;}) options peerPort membershipPort tlsState tlsGroup tlsUnit;
  instance = config.idr.etcd;
  unit = config.systemd.unitName;
  name = "${instance.cluster}@${instance.name}";
  label = types.strMatching "[A-Za-z0-9_.-]+";
  peerURL = address: "http://${top.idr-lib.normalizeHost address}:${toString peerPort}";
  coordinator = instance.membershipCoordinator;
  joining = coordinator != null && coordinator != instance.name && instance.initialClusterState == "existing";
  node = pkgs.writers.writeNu "idr-etcd-join" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.coreutils pkgs.netcat])];
  } (builtins.readFile ./membership.nu);
  parameters = pkgs.writers.writeJSON "etcd-${unit}-join.json" {
    coordinator = instance.peers.${coordinator}.address or "";
    port = membershipPort;
  };
  # etcd's options that the module sets for a member, from its own options.
  owned = {
    inherit (instance) name;
    data-dir = "/var/lib/${unit}";
    cert-file =
      if instance.ca != null
      then "${tlsState name}/served/cert.pem"
      else toString instance.cert.path;
    key-file =
      if instance.ca != null
      then "${tlsState name}/served/key.pem"
      else toString instance.certKey.path;
    initial-cluster = lib.concatStringsSep "," (
      ["${instance.name}=${peerURL instance.address}"]
      ++ lib.mapAttrsToList (name: peer: "${name}=${peerURL peer.address}") instance.peers
    );
    initial-advertise-peer-urls = peerURL instance.address;
    listen-peer-urls = peerURL "::";
    listen-client-urls = "https://[::]:${toString instance.publicPort}";
    advertise-client-urls = "https://${top.idr-lib.normalizeHost instance.publicHostname}:${toString instance.publicPort}";
  };

  issuing = instance.ca != null;
  files = lib.filter (file: file != null) [instance.cert instance.certKey];
  # etcd reopens the served files at each handshake.
  targets =
    if issuing
    then ["${tlsUnit name}.service"]
    else lib.unique (map (file: file.restartTarget) files);
in {
  _class = "service";
  key = toString ./host-service.nix;
  imports = [
    top.self.modules.service.preset
    member.serviceOptions
    (member.service {
      inherit owned;
      launcher = lib.optionals joining [node "join" parameters];
      groups = lib.optional issuing (tlsGroup name) ++ map (secret: secret.group) files;
    })
  ];
  options.idr.etcd =
    options instance.ipv6Prefix instance.cluster instance.name
    // {
      cluster = mkOption {
        type = label;
        description = "Cluster name used by the machine's WireGuard peers.";
      };
      name = mkOption {
        type = label;
        description = "Persistent member name within the cluster.";
      };
      ipv6Prefix = mkOption {
        type = types.str;
        internal = true;
        readOnly = true;
        description = "Prefix supplied by the machine's etcd private network.";
      };
    };
  config = {
    idr.etcd.initialClusterState = lib.mkOptionDefault member.options.initialClusterState.default;
    assertions = [
      {
        assertion = !joining || instance.peers ? ${coordinator};
        message = "etcd ${unit}: the membership coordinator must be this member or one of its peers.";
      }
      {
        assertion =
          if issuing
          then files == []
          else lib.length files == 2;
        message = "etcd ${unit} needs either ca, or cert and certKey.";
      }
    ];
    idr.secrets-used = files ++ lib.optional issuing instance.ca.caKey;
    systemd.service = {
      description = "etcd member ${name}";
      # Keep quorum available until the switch can start the replacement.
      stopIfChanged = false;
      wants = targets;
      after = targets;
      # DynamicUser exposes /var/lib/<unit> through a symlink. Require
      # the actual bind and follow a change of its source on deployment.
      unitConfig.RequiresMountsFor = [
        "/var/lib/private/${unit}"
        (builtins.toJSON (lib.replaceStrings ["%"] ["%%"] (toString instance.dataDir)))
      ];
      serviceConfig = {
        AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
        ExecStartPost = lib.mkIf joining (lib.mkBefore ["${node} confirm-join ${parameters}"]);
      };
    };
  };
}
