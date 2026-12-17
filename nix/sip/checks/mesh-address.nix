# Waits until the workload's mesh address is on its interface. The mesh
# assigns it once it has registered the workload, which can be after the
# workload starts, and baresip listens only on the addresses that it finds when
# it starts.
{pkgs}: {
  serviceConfig = {
    RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
    ExecStartPre = pkgs.writeShellScript "wait-for-mesh-address" ''
      until ${pkgs.iproute2}/bin/ip -6 -o address show dev idr-mesh scope global | ${pkgs.gnugrep}/bin/grep -q ' inet6 '; do
        ${pkgs.coreutils}/bin/sleep 0.25
      done
    '';
  };
}
