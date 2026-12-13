{lib}: let
  # The capabilities that the mesh takes from the units of a workload,
  # which a unit can keep with keepCapabilities.
  removedCapabilities = ["CAP_NET_ADMIN" "CAP_NET_RAW" "CAP_SYS_ADMIN"];
  # Where a unit of the workload runs, by the main unit's name, with the
  # capabilities that it keeps.
  workload = name: confine: kept: let
    removed = lib.subtractLists kept removedCapabilities;
  in {
    # Wanted, not required: a start that fails for a required unit is never
    # repeated, while one that fails itself restarts. The start checks these.
    wants = ["idr-mesh-agent.service" "idr-mesh-apply@${name}.service" "idr-mesh-dns.service" "idr-mesh-netns@${name}.service" "idr-mesh-dns-link@${name}.service" "idr-mesh-publish@${name}.service" "idr-mesh-firewall@${name}.service"];
    requires = ["systemd-tmpfiles-setup.service"];
    # A stop or restart of its namespace, as by hand, stops or restarts the
    # workload too.
    partOf = ["idr-mesh-netns@${name}.service"];
    # After the deployment's rules too, when it restarts the workload: only
    # ordered, as the workload's own firewall unit applies them otherwise.
    after = ["idr-mesh-netns@${name}.service" "idr-mesh-dns-link@${name}.service" "idr-mesh-publish@${name}.service" "idr-mesh-firewall@${name}.service" "idr-mesh-firewall-refresh.service" "idr-mesh-dns.service" "systemd-tmpfiles-setup.service"];
    serviceConfig =
      {
        NetworkNamespacePath = "/run/idr-mesh-netns/${name}/namespace";
        InaccessiblePaths = ["/run/nscd"];
      }
      // lib.optionalAttrs confine {
        CapabilityBoundingSet = lib.mkAfter (lib.optional (removed != []) "~${lib.concatStringsSep " " removed}");
        NoNewPrivileges = true;
        RestrictNamespaces = true;
      };
  };
in {inherit workload removedCapabilities;}
