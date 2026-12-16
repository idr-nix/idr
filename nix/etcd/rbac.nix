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
        permissions =
          role.permissions
          ++ lib.optionals (role.meshRegistration != null) (let
            inherit (role.meshRegistration) root account epoch;
          in [
            {
              target = root;
              prefix = true;
              access = "read";
            }
            {
              target = "${root}proofs/${account}/${toString epoch}/";
              prefix = true;
              access = "write";
            }
          ]);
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
    protected = lib.attrNames (lib.filterAttrs (_: role: role.meshRegistration != null) rbac.roles);
    ids = lib.mapAttrsToList (_: role: role.meshAccess.machine) selected;
    exclusive = user:
      user
      != "root"
      && rbac.users ? ${user}
      && lib.all (other: (lib.elem user rbac.users.${other}.roles) == (user == other)) (lib.attrNames rbac.users);
    label = "idr.etcd.clusters.${name}.rbac";
  in [
    {
      assertion = lib.all exclusive protected;
      message = "${label}: only the corresponding mesh account may hold a role which issues registration proofs.";
    }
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
        exclusive user
        && id.user == user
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
  trustLock = import ./certificate-lock.nix {inherit lib pkgs;} "trust-rbac" (map controllerName (lib.attrNames trusting));
  controllerName = cluster: "idr-etcd-rbac-${cluster}";
  # The member's private endpoint has no certificate.
  verifies = rbac: rbac.caCert != null && rbac.endpoints != [];
  trusting = lib.filterAttrs (_: cluster: verifies cluster.rbac) managed;
  userCredential = name: "user-${top.idr-lib.shortHash 16 name}";
  managed = lib.filterAttrs (_: cluster: cluster.rbac != null) cfg.clusters;
  accounts = rbac:
    rbac.users
    // lib.concatMapAttrs (name: user:
      lib.optionalAttrs (user.overlap != null) {
        ${user.overlap.name} = {
          inherit (user) roles;
          password = top.idr-lib.secretFrom "etcd-previous-${top.idr-lib.shortHash 16 (toString user.password.path + ":" + name)}" {
            previousOf = user.password;
            inherit (user.overlap) retainFor;
          };
        };
      })
    rbac.users;
  passwords = rbac: [rbac.rootPassword] ++ lib.mapAttrsToList (_: user: user.password) (accounts rbac);
  single = rbac: [rbac.rootPassword] ++ lib.concatMap (u: lib.optional (u.overlap == null) u.password) (lib.attrValues rbac.users);
  credentials = lib.concatMap (cluster: passwords cluster.rbac) (lib.attrValues managed);
  # The root password before the configured one, to change it from. A password
  # in a file that the machine does not make may have no previous one yet,
  # and a missing credential fails the controller. A generated one never
  # changes: its rotation is blocked below.
  formerRoot = clusterName: rbac:
    lib.optional (rbac.rootPassword ? source && !(top.idr-lib.isFileSource rbac.rootPassword.source) && (rbac.rootPassword.source.rotationKey or null) == null)
    (top.idr-lib.secretFrom "etcd-rbac-${clusterName}-root-previous" {previousOf = rbac.rootPassword;});
in {
  imports = [
    (top.idr-lib.blockSecretRotation "etcd accepts only one password per user. Coordinate changes to root and stage a second login for clients."
      (lib.optionals cfg.enable (lib.concatMap (cluster: single cluster.rbac) (lib.attrValues managed))))
  ];
  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      assertions =
        lib.mapAttrsToList (clusterName: cluster: {
          assertion = (controller clusterName cluster.rbac).reachable;
          message = "idr.etcd.clusters.${clusterName}.rbac: without endpoints, the controller needs a host member of ${clusterName} on this machine that serves private HTTP. Set endpoints for a member with HTTPS only or on another machine.";
        })
        managed
        ++ lib.mapAttrsToList (name: cluster: let
          users = cluster.rbac.users;
          alternates = lib.concatMap (u: lib.optional (u.overlap != null) u.overlap.name) (lib.attrValues users);
        in {
          assertion = lib.allUnique (alternates ++ lib.attrNames users) && !(lib.elem "root" alternates);
          message = "idr.etcd.clusters.${name}.rbac: each password overlap needs a distinct second username other than root.";
        })
        managed
        ++ lib.concatLists (lib.mapAttrsToList (name: cluster: enrollmentChecks name cluster.rbac) managed);
      idr.secrets-used = credentials ++ lib.concatLists (lib.mapAttrsToList (name: cluster: formerRoot name cluster.rbac) managed);
      # A changed password is set in the cluster.
      idr.secrets-restarts = lib.concatLists (lib.mapAttrsToList (clusterName: cluster:
        map (password: {
          service = controllerName clusterName;
          target = password.restartTarget;
        }) (passwords cluster.rbac))
      managed);

      systemd.tmpfiles.rules = trustLock.files;
      systemd.services =
        lib.mapAttrs' (clusterName: cluster: let
          rbac = cluster.rbac;
          access = controller clusterName rbac;
          online = lib.optional (!access.local) "network-online.target";
          name = controllerName clusterName;
          former = formerRoot clusterName rbac;
          restartTargets = lib.unique (map (password: password.restartTarget) (passwords rbac ++ former));
          signed = enrolled rbac != {};
          protected = lib.filterAttrs (_: role: role.meshRegistration != null) rbac.roles;
          registries = lib.groupBy (name: protected.${name}.meshRegistration.root) (lib.attrNames protected);
          settings = pkgs.writers.writeJSON "${name}.json" {
            roles = rolesOf rbac;
            registrations = lib.mapAttrs (_: names:
              lib.listToAttrs (map (user: let
                inherit (protected.${user}.meshRegistration) epoch account leaseTTLSeconds;
              in
                lib.nameValuePair account {
                  inherit epoch user leaseTTLSeconds;
                  alternate = rbac.users.${user}.overlap.name or null;
                })
              names))
            registries;
            users =
              lib.mapAttrs (name: user: {
                inherit (user) roles;
                primary = rbac.users ? ${name};
                password = userCredential name;
              })
              (accounts rbac);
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
            serviceConfig = top.idr-lib.hardening.network {
              Type =
                if signed
                then "notify"
                else "oneshot";
              NotifyAccess = lib.mkIf signed "all";
              RemainAfterExit = !signed;
              ExecStartPre =
                if verifies rbac
                then "+" + lib.escapeShellArgs (trustLock.command name ++ [trust "prepare" (trustState name) "${rbac.caCert}"])
                # Without a configured certificate, nothing of an earlier one is kept.
                else "+${lib.getExe' pkgs.coreutils "rm"} --recursive --force ${trustState name}";
              ExecStart = "${reconcile} ${settings}" + lib.optionalString signed " ${observer}/bin/idr-etcd-mesh-access";
              Restart = "on-failure";
              RestartSec = "5s";
              TimeoutStartSec = "300s";
              DynamicUser = true;
              # The root password that last worked. It serves where the
              # machine has no previous one, or forgot it while etcd was
              # out of reach.
              RuntimeDirectory = name;
              RuntimeDirectoryMode = "0700";
              RuntimeDirectoryPreserve = true;
              LoadCredential =
                ["root-password:${rbac.rootPassword.path}"]
                ++ map (password: "root-password-previous:${password.path}") former
                ++ lib.mapAttrsToList (name: user: "${userCredential name}:${user.password.path}") (accounts rbac);
            };
          }))
        managed
        # The controller runs only when something changed, so the certificates
        # before the configured one are forgotten by a unit of its own. The
        # controller reads its trust at each run, and needs no restart.
        // lib.mapAttrs' (clusterName: cluster: let
          name = controllerName clusterName;
        in
          lib.nameValuePair "idr-etcd-trust-rbac-${clusterName}" (physical.client {
            description = "Forget replaced certificates of the etcd RBAC controller of ${clusterName}";
            path = [pkgs.coreutils pkgs.openssl];
            serviceConfig = top.idr-lib.hardening.network {
              Type = "oneshot";
              DynamicUser = false;
              ReadWritePaths = ["-${trustState name}"];
              ExecStart = lib.escapeShellArgs (trustLock.command name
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
        lib.mapAttrsToList (clusterName: _: "${controllerName clusterName}.service") managed
        ++ lib.concatMap (clusterName: ["idr-etcd-trust-rbac-${clusterName}.service" "idr-etcd-trust-rbac-${clusterName}.timer"]) (lib.attrNames trusting);
    }))
  ];
}
