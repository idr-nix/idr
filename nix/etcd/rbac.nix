top: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  physical = import ../preset/network/units.nix {inherit lib config;};
  cfg = config.idr.etcd;
  reconcile = pkgs.writers.writeNu "idr-etcd-rbac" (builtins.readFile ./setup-users.nu);
  # What the controller trusts: the configured certificate, and those before
  # it while an endpoint still needs them. See trust.nu.
  trust = pkgs.writers.writeNu "idr-etcd-trust" (builtins.readFile ./trust.nu);
  trustState = name: "/var/lib/idr-etcd-trust/${name}";
  # One at a time: a check of the endpoints, or a run with another
  # configuration.
  locked = name: [(lib.getExe' pkgs.util-linux "flock") "/run/idr-etcd-trust-rbac-${name}.lock"];
  trusting = lib.filterAttrs (_: cluster: cluster.rbac.caCert != null) managed;
  userCredential = name: "user-${top.idr-lib.shortHash 16 name}";
  managed = lib.filterAttrs (_: cluster: cluster.rbac != null) cfg.clusters;
  passwords = rbac: [rbac.rootPassword] ++ lib.mapAttrsToList (_: user: user.password) rbac.users;
in {
  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      idr.secrets-used = lib.concatMap (cluster: passwords cluster.rbac) (lib.attrValues managed);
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
          endpoints = lib.concatStringsSep "," (map (endpoint: "https://${top.idr-lib.normalizeHost endpoint.domain}:${toString endpoint.port}") rbac.endpoints);
          name = "idr-etcd-rbac-${clusterName}";
          restartTargets = lib.unique (map (password: password.restartTarget) (passwords rbac));
          settings = pkgs.writers.writeJSON "${name}.json" {
            inherit (rbac) roles;
            users =
              lib.mapAttrs (name: user: {
                inherit (user) roles;
                password = userCredential name;
              })
              rbac.users;
          };
        in
          lib.nameValuePair name (physical.client {
            description = "Reconcile etcd users and roles";
            # The restart phase itself may already need the new permissions.
            stopIfChanged = false;
            wantedBy = ["multi-user.target"];
            wants = ["network-online.target"] ++ restartTargets;
            after = ["network-online.target"] ++ restartTargets;
            path = [rbac.package pkgs.coreutils pkgs.openssl];
            environment =
              {
                ETCDCTL_ENDPOINTS = endpoints;
                ETCDCTL_WRITE_OUT = "json";
                ETCDCTL_DIAL_TIMEOUT = "5s";
                ETCDCTL_COMMAND_TIMEOUT = "10s";
              }
              // lib.optionalAttrs (rbac.caCert != null) {
                ETCDCTL_CACERT = "${trustState name}/trust.pem";
              };
            unitConfig.StartLimitIntervalSec = 0;
            serviceConfig = {
              Type = "oneshot";
              # Keep the unit active so password restart targets rerun reconciliation.
              RemainAfterExit = true;
              ExecStartPre =
                if rbac.caCert != null
                then "+" + lib.escapeShellArgs (locked name ++ [trust "prepare" (trustState name) "${rbac.caCert}"])
                # With the system's trust, nothing of an earlier certificate is kept.
                else "+${lib.getExe' pkgs.coreutils "rm"} --recursive --force ${trustState name}";
              ExecStart = "${reconcile} ${settings}";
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
      idr.telemetry.sources.idr-etcd.units =
        lib.mapAttrsToList (clusterName: _: "idr-etcd-rbac-${clusterName}.service") managed
        ++ lib.concatMap (clusterName: ["idr-etcd-trust-rbac-${clusterName}.service" "idr-etcd-trust-rbac-${clusterName}.timer"]) (lib.attrNames trusting);
    }))
  ];
}
