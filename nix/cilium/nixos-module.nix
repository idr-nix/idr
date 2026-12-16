top: {
  config,
  lib,
  pkgs,
  ...
}: let
  machine = config;
  services = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submoduleWith {
      class = "service";
      modules = [
        ({
          config,
          options,
          ...
        }: {
          options.services = services;
          config = lib.optionalAttrs (options ? idr.cilium.namespacePath) {
            idr.cilium.namespacePath = machine.systemd.services.${config.systemd.unitName}.serviceConfig.NetworkNamespacePath or null;
          };
        })
      ];
    });
  };
  agents = top.idr-lib.concatMapServices (unit: service:
    lib.optional (service ? idr.cilium.nodeName) {
      inherit unit;
      inherit (service.idr.cilium) nodeName identityFile api cni;
      namespace = service.idr.network.namespace;
      slice = service.idr.slice.name;
      actual = config.systemd.services.${unit}.serviceConfig;
    })
  config.system.services;
  live = lib.filter (a: config.systemd.services.${a.unit}.enable) agents;
  mounts = import ./mounts.nix pkgs;
  owners = pkgs.writeText "cilium-owners.json" (builtins.toJSON {
    namespaces =
      if config ? idr.network.addresses
      then lib.attrNames config.idr.network.addresses
      else null;
    owners = lib.listToAttrs (map (agent:
      lib.nameValuePair agent.cni.lifetime {
        inherit (agent.cni) identity;
        hosts =
          if agent.namespace == "root"
          then "/etc/hosts"
          else "/etc/idr-network/views/${agent.namespace}/hosts";
      })
    live);
  });
  overlap = a: b: a.unit != b.unit && (a.slice == b.slice || lib.hasPrefix "${a.slice}-" b.slice);
in {
  options.system.services = services;
  config = {
    boot.kernelModules = lib.optionals (agents != []) ["vxlan" "sch_ingress" "cls_bpf" "xt_socket" "nf_conntrack"];
    # A propagated stop is not retirement. Only a checked live switch can
    # withdraw an owner, including when the last agent leaves the machine.
    system.preSwitchChecks.idr-cilium = ''
      if [ "$2" != boot ] && [ -d /run/idr-cilium ]; then
        ${mounts} check ${owners}
      fi
    '';
    systemd.services =
      {
        idr-cilium-apply = {
          description = "Retire withdrawn Cilium datapaths and refresh host names";
          requiredBy = ["sysinit-reactivation.target"];
          before = ["sysinit-reactivation.target" "idr-network-prepare.service" "idr-network-retire.service"];
          unitConfig.ConditionPathExists = "/run/idr-cilium";
          # Remove pins in the host mount namespace and clean up packet
          # filters in the network namespace saved by each outgoing agent.
          serviceConfig = top.idr-lib.hardening.hostMounts {
            Type = "oneshot";
            CapabilityBoundingSet = ["CAP_DAC_OVERRIDE" "CAP_NET_ADMIN" "CAP_NET_RAW" "CAP_SYS_ADMIN"];
            RestrictNamespaces = "net";
            RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK" "AF_PACKET"];
            SystemCallFilter = ["@system-service" "umount2" "bpf" "~@keyring" "~userfaultfd"];
            ExecStart = "${mounts} apply ${owners} ${mounts}";
          };
        };
      }
      // lib.listToAttrs (map (a:
        lib.nameValuePair (lib.removeSuffix ".service" a.cni.lifetime) {
          inherit (config.systemd.services.${a.unit}) enable;
        })
      agents);
    assertions = [
      {
        assertion = lib.all (a: (a.actual.Slice or "") == "${a.slice}.slice") live;
        message = "Choose the Cilium worker slice with idr.slice, without overriding serviceConfig.Slice.";
      }
      {
        assertion =
          lib.allUnique (map (a: a.namespace) live)
          && lib.allUnique (map (a: a.actual.NetworkNamespacePath or "root") live);
        message = "Each Cilium agent needs its own network namespace. Check whether physical resolves to root.";
      }
      {
        assertion = lib.allUnique (map (a: [a.api.server a.nodeName]) (lib.filter (a: a.nodeName != null) live));
        message = "Two Cilium agents claim the same Node at the same API.";
      }
      {
        assertion = lib.allUnique (map (a: toString a.identityFile) (lib.filter (a: a.identityFile != null) live));
        message = "Each Cilium agent needs a dedicated worker identityFile.";
      }
      {
        assertion = lib.allUnique (map (a: dirOf (toString a.api.tokenFile.path)) (lib.filter (a: a.api.tokenFile != null) live));
        message = "Give each Cilium agent its own API token directory.";
      }
      {
        assertion = !lib.any (a: lib.any (overlap a) live) live;
        message = "Cilium agents need disjoint slices. A hook on an ancestor slice also applies to its descendants.";
      }
    ];
  };
}
