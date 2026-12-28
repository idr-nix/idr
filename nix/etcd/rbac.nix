top: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  physical = config.idr.network.physical.units;
  controller = import ./controller.nix {inherit top lib config;};
  cfg = config.idr.etcd;
  reconcile = pkgs.writers.writeNu "idr-etcd-rbac" (builtins.readFile ./setup-users.nu);
  observer = import ./access-package.nix {inherit pkgs;};
  enrolled = rbac: lib.filterAttrs (_: role: role.meshAccess != null) rbac.roles;
  publicTrust = authority: let
    inherit (authority) key file;
    data = lib.importJSON file;
    signer = suffix: data."${key}${suffix}_pub_unencrypted" or
      (throw "Missing public verification key for ${key} in ${toString file}. Initialize the mesh signing authority.");
    at = data."${key}_previous_at_unencrypted" or 0;
  in {
    reset = data."${key}_force_unencrypted" or null;
    keys =
      [
        {
          key = signer "";
          until = null;
        }
        {
          key = signer "_next";
          until = null;
        }
      ]
      ++ lib.optional (at != 0) {
        key = signer "_previous";
        until = at + data."${key}_generation_unencrypted".retainFor;
      };
  };
  # Enrollment and trusted keys come from the RBAC host. Nothing in this
  # file depends on a machine's currently deployed workload list.
  rolesOf = rbac: let
    authority = rbac.mesh.authority;
    trust =
      if authority == null
      then throw "Set rbac.mesh.authority on the controller for signed mesh users."
      else publicTrust authority;
  in
    lib.mapAttrs (name: role:
      {
        inherit (role) permissions;
      }
      // lib.optionalAttrs (role.meshAccess != null) {
        meshAccess =
          removeAttrs role.meshAccess ["authority"]
          // trust
          // {
            inherit (rbac.mesh) allowRollback;
            minimumGeneration = rbac.mesh.minimumGeneration.${name} or 0;
          };
      })
    rbac.roles;
  enrollmentChecks = name: rbac: let
    selected = enrolled rbac;
    ids = lib.mapAttrsToList (_: role: role.meshAccess.machine) selected;
    label = "idr.etcd.clusters.${name}.rbac";
  in [
    {
      assertion = selected == {} || rbac.mesh.authority != null;
      message = "${label}.mesh.authority must name a trusted public signing authority for the enrolled users.";
    }
    {
      assertion =
        rbac.mesh.authority
        == null
        || lib.all (role: let
          assigned = role.meshAccess.authority;
          trusted = rbac.mesh.authority;
        in
          (assigned.key == trusted.key && toString assigned.file == toString trusted.file)
          || lib.any (signer: signer.key == (lib.importJSON assigned.file)."${assigned.key}_pub_unencrypted") (publicTrust trusted).keys)
        (lib.attrValues selected);
      message = "${label}: the configured mesh authority does not trust an enrolled machine's signer.";
    }
    {
      assertion = lib.allUnique ids && lib.all (user: selected ? ${user}) (lib.attrNames rbac.mesh.minimumGeneration);
      message = "${label}: give each enrolled machine a unique id and specify generation floors only for enrolled users.";
    }
    {
      assertion = lib.all (user: let
        id = selected.${user}.meshAccess;
      in
        user
        != "root"
        && id.user == user
        && rbac.users ? ${user}
        && lib.all (other: (lib.elem user rbac.users.${other}.roles) == (user == other)) (lib.attrNames rbac.users)
        && selected.${user}.permissions
        == [
          {
            target = "/idr/mesh/${id.ipv6Prefix}/access/${id.machine}/request";
            prefix = false;
            access = "readwrite";
          }
        ]) (lib.attrNames selected);
      message = "${label}: an enrolled mesh role belongs only to its own user and grants only its exact access request key statically.";
    }
  ];
  # What the controller trusts: the configured certificate, and those before
  # it while an endpoint still needs them. See trust.nu.
  trust = pkgs.writers.writeNu "idr-etcd-trust" (builtins.readFile ./trust.nu);
  trustState = name: "/var/lib/idr-etcd-trust/${name}";
  # One at a time: a check of the endpoints, or a run with another
  # configuration.
  locked = name: [(lib.getExe' pkgs.util-linux "flock") "/run/idr-etcd-trust-rbac-${name}.lock"];
  # The member's private endpoint has no certificate.
  verifies = rbac: rbac.caCert != null && rbac.endpoints != [];
  trusting = lib.filterAttrs (_: cluster: verifies cluster.rbac) managed;
  userCredential = name: "user-${top.idr-lib.shortHash 16 name}";
  managed = lib.filterAttrs (_: cluster: cluster.rbac != null) cfg.clusters;
  passwords = rbac: [rbac.rootPassword] ++ lib.mapAttrsToList (_: user: user.password) rbac.users;
  credentials = lib.concatMap (cluster: passwords cluster.rbac) (lib.attrValues managed);
in {
  imports = [
    (top.idr-lib.blockSecretRotation "etcd accepts only one password per user. Coordinate changes to root and stage a second login for clients."
      (lib.optionals cfg.enable credentials))
  ];
  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      assertions =
        lib.mapAttrsToList (clusterName: cluster: {
          assertion = (controller clusterName cluster.rbac).reachable;
          message = "idr.etcd.clusters.${clusterName}.rbac: without endpoints, the controller needs a host member of ${clusterName} on this machine that serves private HTTP. Set endpoints for a member with HTTPS only or on another machine.";
        })
        managed
        ++ lib.concatLists (lib.mapAttrsToList (name: cluster: enrollmentChecks name cluster.rbac) managed);
      idr.secrets-used = credentials;
      # A changed password is set in the cluster.
      idr.secrets-restarts = lib.concatLists (lib.mapAttrsToList (clusterName: cluster:
        map (password: {
          service = "idr-etcd-rbac-${clusterName}";
          target = password.restartTarget;
        }) (passwords cluster.rbac))
      managed);

      systemd.services =
        lib.mapAttrs' (clusterName: cluster: let
          rbac = cluster.rbac;
          access = controller clusterName rbac;
          online = lib.optional (!access.local) "network-online.target";
          name = "idr-etcd-rbac-${clusterName}";
          restartTargets = lib.unique (map (password: password.restartTarget) (passwords rbac));
          signed = enrolled rbac != {};
          settings = pkgs.writers.writeJSON "${name}.json" {
            roles = rolesOf rbac;
            users =
              lib.mapAttrs (name: user: {
                inherit (user) roles;
                password = userCredential name;
              })
              rbac.users;
          };
        in
          lib.nameValuePair name (access.client {
            description = "Reconcile etcd users and roles";
            # The restart phase itself may already need the new permissions.
            stopIfChanged = false;
            wantedBy = lib.mkDefault ["multi-user.target"];
            wants = online ++ restartTargets;
            after = online ++ restartTargets;
            path = [rbac.package pkgs.coreutils pkgs.openssl] ++ lib.optionals signed [pkgs.openssh config.systemd.package];
            environment =
              {
                ETCDCTL_ENDPOINTS = lib.concatStringsSep "," access.endpoints;
                ETCDCTL_WRITE_OUT = "json";
                ETCDCTL_DIAL_TIMEOUT = "5s";
                ETCDCTL_COMMAND_TIMEOUT = "10s";
              }
              // lib.optionalAttrs signed {
                # ssh-keygen looks up its dynamic user before verification.
                # IDR masks /run/nscd to isolate the namespace's DNS lookups.
                LD_LIBRARY_PATH = lib.mkDefault "${config.systemd.package}/lib";
              }
              // lib.optionalAttrs (signed && (config.idr.telemetry.collecting or false)) {
                IDR_MESH_ACCESS_METRICS = "1";
              }
              // lib.optionalAttrs (!access.local && rbac.caBundle != null) {
                ETCDCTL_CACERT = "${rbac.caBundle}";
              }
              // lib.optionalAttrs (verifies rbac) {
                ETCDCTL_CACERT = "${trustState name}/trust.pem";
              };
            unitConfig.StartLimitIntervalSec = 0;
            serviceConfig = {
              Type =
                if signed
                then "notify"
                else "oneshot";
              NotifyAccess = lib.mkIf signed "all";
              RemainAfterExit = !signed;
              ExecStartPre =
                if verifies rbac
                then "+" + lib.escapeShellArgs (locked name ++ [trust "prepare" (trustState name) "${rbac.caCert}"])
                # Without a configured certificate, nothing of an earlier one is kept.
                else "+${lib.getExe' pkgs.coreutils "rm"} --recursive --force ${trustState name}";
              ExecStart = "${reconcile} ${settings}" + lib.optionalString signed " ${observer}/bin/idr-etcd-mesh-access";
              Restart = "on-failure";
              RestartSec = "5s";
              TimeoutStartSec = "300s";
              DynamicUser = true;
              # The root password that last worked, to change it from when it changes.
              RuntimeDirectory = name;
              RuntimeDirectoryMode = "0700";
              RuntimeDirectoryPreserve = true;
              LoadCredential =
                ["root-password:${rbac.rootPassword.path}"]
                ++ lib.mapAttrsToList (name: user: "${userCredential name}:${user.password.path}") rbac.users;
              PrivateTmp = true;
              ProtectHome = true;
              UMask = "0077";
            };
          }))
        managed
        # The controller runs only when something changed, so the certificates
        # before the configured one are forgotten by a unit of its own. The
        # controller reads its trust at each run, and needs no restart.
        // lib.mapAttrs' (clusterName: cluster: let
          name = "idr-etcd-rbac-${clusterName}";
        in
          lib.nameValuePair "idr-etcd-trust-rbac-${clusterName}" (physical.client {
            description = "Forget replaced certificates of the etcd RBAC controller of ${clusterName}";
            path = [pkgs.coreutils pkgs.openssl];
            serviceConfig = {
              Type = "oneshot";
              ExecStart = lib.escapeShellArgs (locked name
                ++ [trust "settle" (trustState name) "${cluster.rbac.caCert}" "" ""]
                ++ map (endpoint: "${top.idr-lib.normalizeHost endpoint.domain}:${toString endpoint.port}") cluster.rbac.endpoints);
            };
          }))
        trusting;
      systemd.timers = lib.mapAttrs' (clusterName: _:
        lib.nameValuePair "idr-etcd-trust-rbac-${clusterName}" {
          description = "Forget replaced certificates of the etcd RBAC controller of ${clusterName}";
          wantedBy = ["timers.target"];
          timerConfig = {
            OnBootSec = "2min";
            OnUnitActiveSec = "5min";
          };
        })
      trusting;
    })
    (lib.optionalAttrs (options ? idr.telemetry) (lib.mkIf (cfg.enable && managed != {}) {
      idr.telemetry.sources.idr-etcd.alerts.idr-mesh-access = lib.mkIf (lib.any (cluster: enrolled cluster.rbac != {}) (lib.attrValues managed)) {
        language = "logql";
        rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
          IdrMeshAccessRejected = {
            expr = ''sum by (machine) (count_over_time({source="idr-etcd"} |= "idr-mesh-access" | json | event="idr-mesh-access" | rejected > 0 | __error__="" [10m])) > 0'';
            annotations.summary = "The mesh access controller on {{ $labels.machine }} rejected a signed declaration. Check its journal for the account and reason.";
          };
          IdrMeshAccessFailed = {
            expr = ''sum by (machine, phase) (count_over_time({source="idr-etcd"} |= "idr-mesh-access" | json | event="idr-mesh-access" | success="false" | __error__="" [5m])) > 1'';
            annotations.summary = "Repeated mesh access failures during {{ $labels.phase }} on {{ $labels.machine }}.";
          };
          IdrMeshAccessSlow = {
            expr = ''sum by (machine, phase) (count_over_time({source="idr-etcd"} |= "idr-mesh-access" | json | event="idr-mesh-access" | seconds > 10 or cpu > 1 | __error__="" [10m])) > 0'';
            annotations.summary = "Mesh access {{ $labels.phase }} on {{ $labels.machine }} took over 10 seconds or used over one CPU second.";
          };
        };
      };
      idr.telemetry.sources.idr-etcd.units =
        lib.mapAttrsToList (clusterName: _: "idr-etcd-rbac-${clusterName}.service") managed
        ++ lib.concatMap (clusterName: ["idr-etcd-trust-rbac-${clusterName}.service" "idr-etcd-trust-rbac-${clusterName}.timer"]) (lib.attrNames trusting);
    }))
  ];
}
