# Local worker checks use systemd and the CRI over Unix sockets. The RPC
# unit talks to the controller. Reading a mapped worker's mounts requires
# access through /proc/<init>/root; connecting to its sockets needs write
# access even for host root.
top: rec {
  state = "/var/lib/idr-kubernetes-drain";
  roots = "/nix/var/nix/gcroots/idr-kubernetes-drain";
  local = top.idr-lib.hardening.service {
    DynamicUser = false;
    User = "root";
    PrivateNetwork = true;
    RestrictAddressFamilies = ["AF_UNIX"];
    CapabilityBoundingSet = ["CAP_DAC_OVERRIDE" "CAP_SYS_PTRACE"];
    ProtectControlGroups = true;
    ReadWritePaths = [state];
  };
  # Taking a turn pins the prior bundle. Recovery can also change the
  # current selection and publish the gate for the next service start.
  maintenance =
    local
    // {
      ReadWritePaths = local.ReadWritePaths ++ ["/run/idr-kubernetes-drain.lock" "${roots}-previous"];
    };
  recovery =
    maintenance
    // {
      ReadWritePaths = maintenance.ReadWritePaths ++ [roots "/run/idr-kubernetes-drain"];
    };
}
