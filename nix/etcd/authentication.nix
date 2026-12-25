# Keeps clients from the private HTTP port of a member until its cluster has
# authentication: until then, anyone who reaches the port administers the
# cluster. The member itself says when, so it does not matter where the RBAC
# controller runs or whether it succeeds.
top: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  inherit (import ./host-names.nix {inherit top;}) namespace serves rbacGroup;
  inherit (top.idr-lib) hardening;
  cfg = config.idr.etcd;
  members = lib.filter (instance: (serves instance).http) (top.idr-lib.concatMapServices (unit: service:
    lib.optional ((service.idr.etcd.mode or null) == "host") (service.idr.etcd // {inherit unit;}))
  config.system.services);
  awaiting = lib.filter (instance: instance.awaitAuthentication) members;
  unitName = instance: "idr-etcd-authentication-${instance.cluster}@${instance.name}";
  table = "idr_etcd_authentication";
  # Only the member's own namespace has this table, beside those that
  # idr-network manages. A proxy of a link connects over loopback, so there
  # the group of the connecting process decides. An earlier configuration may
  # have left the table closed.
  rules = instance:
    pkgs.writeText "${unitName instance}.nft" (''
        destroy table inet ${table}
      ''
      + lib.optionalString instance.awaitAuthentication ''
        table inet ${table} {
          chain input {
            type filter hook input priority filter; policy accept;
            iifname != "lo" tcp dport ${toString instance.clientPort} reject with tcp reset
          }
          chain output {
            type filter hook output priority filter; policy accept;
            tcp dport ${toString instance.clientPort} oifname "lo" meta skgid != "${rbacGroup}" reject with tcp reset
          }
        }
      '');
  await = pkgs.writers.writeNu "idr-etcd-await-authentication" (builtins.readFile ./await-authentication.nu);
in {
  config = lib.mkMerge [
    (lib.mkIf (cfg.enable && members != []) {
      idr.privateGroups = [
        {
          name = rbacGroup;
          owner = "etcd RBAC controllers";
        }
      ];
      systemd.services = lib.mkMerge (map (instance: {
          # Before each start of etcd, whose data may be new.
          ${instance.unit}.serviceConfig.ExecStartPre = ["+${lib.getExe pkgs.nftables} --file ${rules instance}"];
        })
        members
        ++ map (instance: {
          ${unitName instance} = {
            description = "Open etcd ${instance.cluster}@${instance.name} to clients once it has authentication";
            # Each start of the member pulls it in.
            wantedBy = ["${instance.unit}.service"];
            after = ["${instance.unit}.service"];
            path = [pkgs.etcd pkgs.nftables config.systemd.package];
            environment.XDG_CONFIG_HOME = "/var/empty";
            unitConfig.StartLimitIntervalSec = 0;
            serviceConfig = hardening.network {
              # Restarts the controller.
              DynamicUser = false;
              Group = rbacGroup;
              AmbientCapabilities = ["CAP_NET_ADMIN"];
              NetworkNamespacePath = "/run/idr-network/namespaces/${namespace instance}/namespace";
              Type = "exec";
              ExecStart =
                lib.escapeShellArgs ([await table (toString instance.clientPort)]
                  ++ lib.optional ((cfg.clusters.${instance.cluster}.rbac or null) != null) "idr-etcd-rbac-${instance.cluster}.service");
              Restart = "on-failure";
              RestartSec = "2s";
            };
          };
        })
        awaiting);
    })
    (lib.optionalAttrs (options ? idr.telemetry) (lib.mkIf (cfg.enable && awaiting != []) {
      idr.telemetry.sources.idr-etcd.units = map (instance: "${unitName instance}.service") awaiting;
    }))
  ];
}
