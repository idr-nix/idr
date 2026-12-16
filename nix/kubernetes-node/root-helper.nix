# Service settings of a helper that runs as root for access to root's files
# alone. Besides its capabilities it loses Unix sockets, through which any
# process of root can have systemd or a container runtime act for it.
top: let
  inherit (top.inputs.nixpkgs) lib;
in
  removeAttrs top.idr-lib.hardening.settings ["DynamicUser"]
  // {
    User = "root";
    # The network module subtracts from this set afterwards.
    CapabilityBoundingSet = lib.mkBefore [""];
    RestrictAddressFamilies = ["AF_INET" "AF_INET6"];
  }
