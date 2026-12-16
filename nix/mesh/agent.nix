{
  hardening,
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
  cfg = config.idr.mesh;
  port = toString cfg.portRange.from;
  # Journals and instance IDs. A dynamic user's state lives below /var/lib/private.
  state = ["idr-mesh-agent"];
  private = map (name: "/var/lib/private/${name}") state;
  # Readers of peer adverts need neither netd's control socket nor
  # the agent's private runtime directory.
  transports = "/run/idr-mesh-transport";
in {
  options.idr.mesh.transportFile = lib.mkOption {
    type = lib.types.nullOr lib.types.path;
    default =
      if config.idr.connectivity.enable or false
      then "/run/idr-connectivity/advert.json"
      else null;
    defaultText = lib.literalMD "`/run/idr-connectivity/advert.json` with `idr.connectivity.enable`";
    internal = true;
    description = "Where a service on this machine writes how other machines reach its stable address. Registrations carry it, and peers on two machines that both have one use the stable address.";
  };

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
        {
          name = "idr-mesh-transport";
          owner = "mesh transport advertisements";
        }
      ];

      idr.network.underlay.enable = true;

      # Registers every up workload, discovers its peers and retires removed
      # workloads. It asks netd for the privileged work, and the underlay
      # service about the physical network.
      systemd.services.idr-mesh-agent = cfg.etcdClient {
        description = "Mesh agent";
        wantedBy = ["multi-user.target"];
        # Rolling workloads still need the agent during the switch.
        stopIfChanged = false;
        wants = ["network-online.target" "idr-mesh-netd.socket" "idr-underlay.socket"] ++ meshEtcd.targets;
        # Keep the host's addresses while workloads that stop before the
        # agent flush their network filesystems. Scripted networking can
        # remove an address independently of network-online.target.
        after =
          ["network-online.target" "idr-mesh-netd.socket" "idr-underlay.socket"]
          ++ meshEtcd.targets
          ++ lib.optionals (!config.networking.useNetworkd) (map (interface: "network-addresses-${interface.name}.service") (lib.attrValues config.networking.interfaces));
        # A changed inventory reloads the agent, which reconciles its workloads.
        reloadTriggers =
          [config.environment.etc."idr-mesh/services.json".source]
          ++ lib.optional (config.environment.etc ? "idr-mesh/access.json") config.environment.etc."idr-mesh/access.json".source;
        unitConfig = {
          RequiresMountsFor = private;
          StartLimitIntervalSec = 0;
        };
        serviceConfig = hardening.network {
          Type = "exec";
          ExecStart = utils.escapeSystemdExecArgs (
            [meshExe "agent"]
            ++ lib.concatMap (address: ["--public-address" address]) cfg.publicAddresses
            ++ lib.optionals (cfg.transportFile != null) ["--transport" cfg.transportFile]
            ++ [port meshEtcd.clusters]
          );
          # As root. The dynamic user can have changed since the last start.
          ExecStartPre = map (command: "+${lib.getExe' pkgs.coreutils (lib.head command)} ${utils.escapeSystemdExecArgs (lib.tail command)}") [
            ["mkdir" "--parents" "--mode=0750" transports]
            ["chown" "--reference=/run/private/idr-mesh-agent" transports]
            ["chgrp" "idr-mesh-transport" transports]
          ];
          ExecReload = "${lib.getExe' pkgs.coreutils "kill"} -HUP $MAINPID";
          # A stopped agent holds no registration, however it stopped.
          ExecStopPost = "-${lib.getExe pkgs.findutils} /run/idr-mesh-agent/registered -mindepth 1 -delete";
          Restart = "always";
          RestartSec = "5s";
          # Every workload and attachment holds two connections to etcd.
          LimitNOFILE = 16384;
          PrivateUsers = true;
          SupplementaryGroups = ["idr-mesh" "idr-underlay"] ++ meshEtcd.groups;
          StateDirectory = state;
          StateDirectoryMode = "0700";
          RuntimeDirectory = ["idr-mesh-agent" "idr-mesh-addresses"];
          # The first is where root proposes workloads' shared values, in
          # directories that netd creates, writable for the agent's group.
          ReadWritePaths = ["-/var/lib/idr-mesh/shared" "-${transports}"];
          RuntimeDirectoryMode = "0755";
          # Retained discovery snapshots keep peers usable while etcd is
          # unreachable, also across a stop and start of the agent.
          RuntimeDirectoryPreserve = true;
        };
      };
    }
  ]);
}
