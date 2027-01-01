top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/service.nix];

  flake.modules.service.mariadb = lib.modules.importApply ./service-module.nix top;
  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (lib.hasSuffix "-linux" system) {
      # Runs the pinned nixpkgs client over the service's socket, which is visible in the host namespace.
      packages.idr-mariadb = pkgs.writers.writeNuBin "idr-mariadb" ''
        def --wrapped main [service: string, ...args: string] {
          if $service !~ "^[A-Za-z0-9_][A-Za-z0-9_.-]*$" {
            error make {msg: "Invalid service name."}
          }
          let pid = systemctl show --property=MainPID --value $"($service).service" | str trim
          if $pid in ["" "0"] {
            error make {msg: $"($service).service is not running."}
          }
          let socket = $"/run/mariadb-($service)/mysqld.sock"
          if ($socket | path type) != "socket" {
            error make {msg: $"($socket) is not a socket."}
          }
          exec ${lib.getExe' pkgs.mariadb "mariadb"} --no-defaults $"--socket=($socket)" --user=root ...$args
        }
      '';
    };
}
