top: {lib, ...}: {
  flake.modules.service.mongodb = lib.modules.importApply ./service-module.nix top;
  imports = top.idr-lib.importApplyAll top [./check.nix ./sharding.nix];
  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (lib.hasSuffix "-linux" system) {
      idr.packages.percona-backup-mongodb.package = pkgs.callPackage ./pbm.nix {};
      packages.idr-mongodb = pkgs.writers.writeNuBin "idr-mongodb" ''
        def --wrapped main [service: string, ...args: string] {
          let pid = systemctl show --property=MainPID --value $"($service).service" | str trim
          let file = $"/run/mongodb/($service)-apply/plan.json"
          let plan = open $file
          let enter = [${lib.getExe' pkgs.util-linux "nsenter"} --target $pid --mount --net --]
          if ($args | first 1) == ["pbm"] {
            let password = $plan.users.idr-backup.password | url encode --all
            with-env {PBM_MONGODB_URI: $"mongodb://idr-backup:($password)@127.0.0.1:($plan.port)/?authSource=admin"} {
              exec ...$enter ${lib.getExe' (pkgs.callPackage ./pbm.nix {}) "pbm"} ...($args | skip 1)
            }
          }
          with-env {IDR_MONGO_PLAN: $file} {
            let extra = if ($args | is-empty) { ["--shell"] } else { $args }
            exec ...$enter ${lib.getExe' pkgs.mongosh "mongosh"} --norc --quiet $"mongodb://127.0.0.1:($plan.port)/admin?directConnection=true" --file ${./login.js} ...$extra
          }
        }
      '';
    };
}
