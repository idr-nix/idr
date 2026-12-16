{
  meshExe,
  meshEtcd,
}: {
  config,
  lib,
  options,
  pkgs,
  utils,
  ...
}: let
  physical = import ../preset/network/units.nix {inherit config lib;};
  hardening = import ../systemd/hardening.nix lib;
  cfg = config.idr.mesh;
  port = toString cfg.portRange.from;
  # Journals and instance IDs. A dynamic user's state lives below /var/lib/private.
  state = ["idr-mesh-agent"];
  private = map (name: "/var/lib/private/${name}") state;
in {
  config = lib.mkIf cfg.enable (lib.mkMerge [
    (lib.optionalAttrs (options.environment ? persistence) {
      environment.persistence = lib.mkIf (config.idr.preset.impermanence.enable or false) {
        ${config.idr.preset.impermanence.persistDir or "/persist"}.directories =
          map (directory: {
            inherit directory;
            user = "root";
            group = "root";
            mode = "0700";
          })
          # And the keys of the certificate authorities that services hold,
          # instance names and when each instance first saw its declarations.
          (private ++ ["/var/lib/idr-mesh-ca" "/var/lib/idr-mesh-names" "/var/lib/idr-mesh-declarations"]);
      };
    })
    {
      # netd accepts the agent's requests from this group.
      idr.privateGroups = [
        {
          name = "idr-mesh";
          owner = "mesh agent";
        }
      ];

      systemd.sockets.idr-mesh-agent = physical.socket {
        description = "Mesh host network notifications";
        wantedBy = ["sockets.target"];
        socketConfig = {
          # Link, IPv4/IPv6 address, route and rule groups, plus RTNLGRP_NEXTHOP.
          ListenNetlink = "route 2147747281";
          TriggerLimitIntervalSec = 0;
        };
      };

      # Collects the host's transport addresses, registers every up workload,
      # discovers its peers, probes their health and retires removed workloads.
      # It asks netd for the privileged work.
      systemd.services.idr-mesh-agent = physical.client {
        description = "Mesh agent";
        wantedBy = ["multi-user.target"];
        # Rolling workloads still need the agent during the switch.
        stopIfChanged = false;
        requires = ["idr-mesh-agent.socket"];
        wants = ["network-online.target" "idr-mesh-netd.socket"] ++ meshEtcd.targets;
        # Keep the host's addresses while workloads that stop before the
        # agent flush their network filesystems. Scripted networking can
        # remove an address independently of network-online.target.
        after =
          ["network-online.target" "idr-mesh-agent.socket" "idr-mesh-netd.socket"]
          ++ meshEtcd.targets
          ++ lib.optionals (!config.networking.useNetworkd) (map (interface: "network-addresses-${interface.name}.service") (lib.attrValues config.networking.interfaces));
        # A changed inventory reloads the agent, which reconciles its workloads.
        reloadTriggers = [config.environment.etc."idr-mesh/services.json".source];
        unitConfig = {
          RequiresMountsFor = private;
          StartLimitIntervalSec = 0;
        };
        serviceConfig = hardening.network {
          Type = "exec";
          ExecStart = utils.escapeSystemdExecArgs (
            [meshExe "agent"]
            ++ lib.concatMap (address: ["--public-address" address]) cfg.publicAddresses
            ++ [port meshEtcd.clusters]
          );
          ExecReload = "${lib.getExe' pkgs.coreutils "kill"} -HUP $MAINPID";
          # A stopped agent holds no registration, however it stopped.
          ExecStopPost = "${lib.getExe' pkgs.coreutils "rm"} -rf /run/idr-mesh-agent/registered";
          Restart = "always";
          RestartSec = "5s";
          PrivateUsers = true;
          SupplementaryGroups = ["idr-mesh"] ++ meshEtcd.groups;
          StateDirectory = state;
          StateDirectoryMode = "0700";
          RuntimeDirectory = ["idr-mesh-agent" "idr-mesh-addresses"];
          # Where root proposes workloads' shared values, in directories that
          # netd creates, writable for the agent's group.
          ReadWritePaths = ["-/var/lib/idr-mesh/shared"];
          RuntimeDirectoryMode = "0755";
          # Retained discovery snapshots keep peers usable while etcd is
          # unreachable, also across a stop and start of the agent.
          RuntimeDirectoryPreserve = true;
        };
      };
    }
  ]);
}
