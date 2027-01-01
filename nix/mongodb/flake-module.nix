top: {lib, ...}: {
  flake.modules.service.mongodb = lib.modules.importApply ./service-module.nix top;
  flake.modules.nixos.mongodb = {
    config,
    options,
    ...
  }: let
    directories = top.idr-lib.concatMapServices (_: service:
      lib.optional (service ? idr.mongodb && service ? idr.stateDirectories.backupStatus && !(service ? idr.dataDirs.backupStatus)) {
        directory = service.idr.stateDirectories.backupStatus;
        mode = "0700";
      })
    (config.system.services or {});
  in {
    # A machine that imports the module twice must not list a directory twice.
    key = "${toString ./flake-module.nix}#nixos.mongodb";
    config = lib.optionalAttrs (options ? environment.persistence) {
      environment.persistence = lib.mkIf ((config.idr.preset.impermanence.enable or false) && directories != []) {
        ${config.idr.preset.impermanence.persistDir or "/persist"}.directories = directories;
      };
    };
  };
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
