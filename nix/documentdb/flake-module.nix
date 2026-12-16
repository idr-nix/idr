top: {lib, ...}: {
  flake.modules.service.documentdb = lib.modules.importApply ./service-module.nix top;
  imports = top.idr-lib.importApplyAll top [./check.nix ./yugabyte-check.nix];
  idr.reminders.documentdb = {
    description = ''
      Check whether nixpkgs builds DocumentDB and its gateway against
      the selected PostgreSQL and ICU. When available, remove the Debian
      package extraction and ICU 74 dependency from nix/documentdb,
      then run documentdb-postgresql for each supported major. Verify
      whether a matched no-op upsert now reports updatedExisting.
    '';
    lastReviewedAt = 1797278400;
    reviewIntervalSec = 60 * 24 * 60 * 60;
  };
  idr.reminders.yugabyte-documentdb = {
    description = ''
      Check YugabyteDB releases for the bundled gateway, secondary indexes
      and narrower roles. When the release includes the gateway, remove
      yugabyte-gateway.nix and the separate gateway unit for that backend,
      then run documentdb-yugabytedb with the bundled worker.
    '';
    lastReviewedAt = 1797278400;
    reviewIntervalSec = 30 * 24 * 60 * 60;
  };
  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      idr.packages =
        {
          yugabyte-documentdb-gateway = {
            package = pkgs.callPackage ./yugabyte-gateway.nix {
              inherit (top.self.packages.${system}) yugabytedb;
            };
            update = pkgs.writers.writeNu "update-yugabyte-documentdb-gateway" ''
              ^${lib.getExe pkgs.nix-update} --flake yugabyte-documentdb-gateway --version=skip --custom-dep errorMapping --override-filename nix/documentdb/yugabyte-gateway.nix
            '';
          };
        }
        // lib.genAttrs ["documentdb-gateway" "postgresql-17-documentdb" "postgresql-18-documentdb"] (name: {
          package = pkgs.callPackage ./package.nix {
            postgresql =
              if name == "documentdb-gateway"
              then null
              else pkgs."postgresql_${builtins.substring 11 2 name}";
          };
          update = pkgs.writers.writeNu "update-documentdb" ''
            let repo = "https://github.com/documentdb/documentdb/releases"
            let tag = http get "https://api.github.com/repos/documentdb/documentdb/releases/latest" | get tag_name
            let version = $tag | str replace -r '^v' ""
            let hashes = http get --raw $"($repo)/download/($tag)/SHA256SUMS" | lines | parse --regex '^(?<hash>[0-9a-f]{64}) +(?<file>ubuntu24[.]04-(documentdb-gateway|postgresql-(17|18)-documentdb)_.+_(amd64|arm64)[.]deb)$'
            if ($hashes | length) != 6 { error make {msg: "Expected six DocumentDB downloads"} }
            $hashes | each {|row| [$row.file $row.hash]} | into record | to json | save --force nix/documentdb/hashes.json
            open --raw nix/documentdb/package.nix | str replace --regex 'version *= *"[^"]+"' $'version = "($version)"' | save --force nix/documentdb/package.nix
          '';
        });
    };
}
