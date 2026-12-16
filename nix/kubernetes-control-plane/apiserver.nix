{
  cfg,
  lib,
  idr-lib,
  k,
  address,
  pkgs,
  versions,
  guard,
  unit,
  systemdPackage,
}: let
  inherit (lib) mkOption types;
  inherit (cfg) etcd serviceAccount kubelet;
  bundle = kind: file:
    if cfg.nodeAuthorities == null
    then "${file}"
    else if kind == "serving"
    then "/run/credentials/${unit}.service/idr-kubelet-ca"
    else "/run/worker-trust/client.pem";
  version = versions.effective cfg;
  oldest = versions.oldest cfg;
  directory = "${unit}-emulation";
  selected = "/run/${directory}/version";
  existing = lib.mapNullable versions.parse etcd.existingVersion;
  # Kubernetes joins the prefix to "/" and cleans the resulting path.
  root = lib.last (lib.toList (cfg.flags.etcd-prefix or "/registry"));
  prefix = lib.removeSuffix "/" (toString (/. + "/${root}")) + "/";
  settings = pkgs.writeText "kubernetes-api-version.json" (builtins.toJSON {
    inherit version oldest selected existing prefix unit;
    systemctl = "${systemdPackage}/bin/systemctl";
    address = cfg.advertiseAddress;
    key = "/idr/kubernetes/versions/${builtins.hashString "sha256" prefix}";
    etcdctl = lib.getExe' pkgs.etcd "etcdctl";
    arguments =
      ["--endpoints=${lib.concatStringsSep "," etcd.servers}"]
      ++ lib.optional (etcd.caFile != null) "--cacert=${etcd.caFile}"
      ++ lib.optionals (etcd.client != null) ["--cert=${etcd.client.cert.path}" "--key=${etcd.client.certKey.path}"];
  });
  ranges = lib.splitString "," cfg.serviceClusterIPRange;
  family = index: range: let
    parts = lib.splitString "/" range;
    ip = lib.head parts;
    v4 = idr-lib.isIPv4 ip;
    v6 = idr-lib.isIPv6 ip;
    prefix = lib.last parts;
    bits =
      if v4
      then 32
      else 128;
    # ServiceIPRange reserves at least eight addresses in the primary range.
    minimumHostBits =
      if index == 0
      then 3
      else 0;
  in
    if
      lib.length parts
      != 2
      || !(v4 || v6)
      || builtins.match "[0-9]{1,3}" prefix == null
      || lib.toIntBase10 prefix > bits - minimumHostBits
    then null
    else if v4
    then 4
    else 6;
  families = lib.imap0 family ranges;
  reconcile = lib.last (lib.toList (cfg.flags.endpoint-reconciler-type or "lease")) != "none";
  ip = cfg.advertiseAddress;
  # Go treats IPv4-mapped addresses as IPv4 for both family and endpoint checks.
  dotted = builtins.match "(.*:)([0-9.]+[.][0-9]+)" ip;
  expanded =
    (lib.network.ipv6.fromString (
      if dotted == null
      then ip
      else let
        octets = map lib.toIntBase10 (lib.splitString "." (lib.last dotted));
        pair = a: b: lib.toHexString (256 * lib.elemAt octets a + lib.elemAt octets b);
      in "${lib.head dotted}${pair 0 1}:${pair 2 3}"
    )).address;
  v4 = idr-lib.isIPv4 ip;
  mapped = !v4 && lib.hasPrefix "0:0:0:0:0:ffff:" expanded;
  # Kubernetes resolves unspecified addresses from the bind address before
  # ValidateEndpointIP checks for loopback and link-local endpoints.
  validEndpoint =
    if v4
    then builtins.match "(127|169[.]254|224[.]0[.]0)[.].*" ip == null
    else if mapped
    then builtins.match "0:0:0:0:0:ffff:(7f..:.*|a9fe:.*|e000:[0-9a-f]{1,2})" expanded == null
    else builtins.match "(0:0:0:0:0:0:0:1|fe[89ab].:.*|ff.2:.*)" expanded == null;
  disabled = lib.concatMap (lib.splitString ",") (lib.toList (cfg.flags.disable-admission-plugins or ""));
  # Kubernetes extends the tokens of Pods to a year. A client can ask for
  # more, up to the configured limit.
  limit = cfg.flags.service-account-max-token-expiration or null;
  issuing = k.issuing {
    what = "The API server of ${unit}";
    key = serviceAccount.signingKey;
    lifetime =
      if limit == null
      then 365 * 86400
      else lib.mapNullable (lib.max (365 * 86400)) (k.seconds (lib.last (lib.toList limit)));
    setting = "flags.service-account-max-token-expiration";
  };
in {
  inherit selected;
  options = {
    advertiseAddress = mkOption {
      type = address;
      description = "IP advertised as this replica's backend for the kubernetes Service, reachable from Pods.";
    };
    serviceClusterIPRange = mkOption {
      type = types.nonEmptyStr;
      description = "Service CIDR or comma-separated dual-stack pair, primary family first.";
    };
    clientCAFile = mkOption {
      type = types.path;
      description = "Public trust bundle for API clients. Include worker issuers here unless nodeAuthorities supplies them.";
    };
    etcd = {
      existingVersion = mkOption {
        type = types.nullOr (types.strMatching "[0-9]+[.][0-9]+");
        default = null;
        example = "1.36";
        description = "Minor version that last served an existing database without an IDR version record. Only used when adopting such a database.";
      };
      servers = mkOption {
        type = types.nonEmptyListOf (types.strMatching "https?://[^/,@?#[:space:]]+");
        description = "Client endpoints of the external etcd cluster.";
      };
      caFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = "PEM trust bundle for HTTPS etcd endpoints using a private issuer.";
      };
      client = mkOption {
        type = types.nullOr k.types.leaf;
        default = null;
        description = "Client certificate and key for mutual TLS to etcd.";
      };
    };
    serviceAccount = {
      issuers = mkOption {
        type = types.nonEmptyListOf types.nonEmptyStr;
        description = "Accepted token issuers in order. The first issues new tokens.";
      };
      audiences = mkOption {
        type = types.nonEmptyListOf types.nonEmptyStr;
        description = "API token audiences kept stable across issuer changes.";
      };
      signingKey = mkOption {
        type = idr-lib.types.secret;
        description = "Private key for new ServiceAccount tokens.";
      };
      keyFiles = mkOption {
        type = types.nonEmptyListOf types.path;
        description = "Public PEM verification keys of all accepted ServiceAccount signers.";
      };
    };
    kubelet = {
      caFile = mkOption {
        type = types.path;
        description = "Public issuer bundle for kubelet HTTPS servers.";
      };
      client = mkOption {
        type = k.types.leaf;
        description = "Dedicated client credential trusted by the workers and authorized for kubelet operations.";
      };
    };
  };

  defaults = {
    anonymous-auth = false;
    kubelet-preferred-address-types = "Hostname";
    # Otherwise a stop refuses connections at once, then waits up to a minute
    # for the clients' open watches to end.
    shutdown-send-retry-after = true;
  };
  flags =
    {
      advertise-address = cfg.advertiseAddress;
      service-cluster-ip-range = cfg.serviceClusterIPRange;
      authorization-mode = "Node,RBAC";
      enable-admission-plugins = ["NodeRestriction"] ++ lib.toList (cfg.flags.enable-admission-plugins or []);
      client-ca-file = bundle "client" cfg.clientCAFile;
      etcd-servers = lib.concatStringsSep "," etcd.servers;
      service-account-issuer = serviceAccount.issuers;
      service-account-signing-key-file = serviceAccount.signingKey;
      service-account-key-file = map (file: "${file}") serviceAccount.keyFiles;
      api-audiences = lib.concatStringsSep "," serviceAccount.audiences;
      kubelet-certificate-authority = bundle "serving" kubelet.caFile;
      kubelet-client-certificate = kubelet.client.cert;
      kubelet-client-key = kubelet.client.certKey;
    }
    // lib.optionalAttrs (etcd.caFile != null) {
      etcd-cafile = "${etcd.caFile}";
    }
    // lib.optionalAttrs (etcd.client != null) {
      etcd-certfile = etcd.client.cert;
      etcd-keyfile = etcd.client.certKey;
    };
  reserved = key: lib.elem key ["etcd-cafile" "etcd-certfile" "etcd-keyfile" "authorization-config" "service-account-signing-endpoint"];
  # It serves until a switch can start the replacement.
  config.systemd.service.stopIfChanged = lib.mkDefault false;
  config.systemd.service.wants = ["${unit}-version.service"];
  config.systemd.services.version = {
    description = "Coordinate the minor version of ${unit} with its peers";
    after = ["${unit}.service"];
    bindsTo = ["${unit}.service"];
    partOf = ["${unit}.service"];
    restartIfChanged = false;
    serviceConfig = idr-lib.hardening.service {
      Type = "exec";
      # Only the coordinator can request a rolling restart of its API.
      DynamicUser = false;
      User = "root";
      SupplementaryGroups = lib.unique (map (s: s.group) (k.leafSecrets etcd.client));
      ExecStart = "${guard} follow ${settings}";
      Restart = "on-failure";
      RestartSec = "10s";
    };
  };
  config.idr.telemetry.alerts.idr-kubernetes-control-plane-failures.rules.IdrKubernetesAPIVersionCheckSlow = lib.mapAttrsRecursive (_: lib.mkDefault) {
    expr = ''sum by (machine, source) (count_over_time({source="${unit}"} |= "api_version_guard " | logfmt | elapsed_seconds > 5 or cpu_seconds > 1 | __error__ = "" [15m])) > 0'';
    annotations.summary = "Checking API versions for {{ $labels.source }} on {{ $labels.machine }} took over 5 seconds or consumed over 1 CPU second. Its journal shows the phase and etcd call count.";
  };
  config.systemd.service.serviceConfig = {
    RuntimeDirectory = directory;
    # Keep the invocation's actual version and database through daemon-reload.
    LoadCredential = ["idr-kubernetes-version:${settings}"];
    ExecStartPre = ["${guard} start %d/idr-kubernetes-version"];
    ExecStartPost = ["${guard} ready %d/idr-kubernetes-version"];
    # systemd has removed the credentials by then. The stop needs only the
    # record's key and the way to etcd, which it reads from the deployed
    # settings. An unreachable etcd at shutdown leaves this address registered.
    ExecStopPost = ["-${guard} stop ${settings}"];
  };
  # It follows changes of these files itself, as of `live`.
  followed = ["proxy-client-cert-file" "proxy-client-key-file"];
  restart = [serviceAccount.signingKey];
  config.idr.secrets-issuer-retention = issuing.retention;
  live = k.leafSecrets etcd.client ++ k.leafSecrets kubelet.client;
  assertions =
    [
      {
        assertion = existing == null || versions.adjacent version existing || (oldest.major == existing.major && oldest.minor <= existing.minor && existing.minor < version.minor);
        message = "The API server must be within one minor version of etcd.existingVersion. Once the database has been adopted, remove existingVersion.";
      }
      {
        assertion =
          !lib.elem null families
          && lib.allUnique families
          && (!reconcile || (lib.head families == 4) == (v4 || mapped));
        message = "Use one Service CIDR per family with at least eight addresses in the primary range. Reconciled API endpoints must match the primary family.";
      }
      {
        assertion = !reconcile || validEndpoint;
        message = "API endpoint reconciliation needs an advertiseAddress outside loopback and link-local ranges.";
      }
      {
        assertion = (etcd.caFile == null && etcd.client == null) || lib.all (lib.hasPrefix "https://") etcd.servers;
        message = "Use HTTPS on all etcd endpoints when providing etcd TLS credentials.";
      }
      {
        assertion = lib.intersectLists disabled ["NodeRestriction" "CertificateApproval"] == [];
        message = "Worker authorization relies on NodeRestriction and CertificateApproval admission.";
      }
    ]
    ++ issuing.assertions;
}
