top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/yugabytedb.nix ./checks/lifecycle.nix];

  flake.modules.service.yugabytedb = lib.modules.importApply ./service-module.nix top;

  perSystem = {pkgs, ...}: let
    package = pkgs.callPackage ./package.nix {};
    series = lib.versions.majorMinor package.version;
  in {
    packages = lib.optionalAttrs (lib.meta.availableOn pkgs.stdenv.hostPlatform package) {
      yugabytedb = package;
      idr-yugabytedb = pkgs.callPackage ./admin.nix {};
    };

    idr.packages.${package.pname} = {
      inherit package;
      # The release archives' names carry a build number, which the Git
      # tags do not: the release notes link the archives.
      update = pkgs.writers.writeNu "update-${package.pname}" ''
        let page = http get "https://docs.yugabyte.com/stable/releases/ybdb-releases/v${series}/"
        let found = $page | parse --regex 'https://software[.]yugabyte[.]com/releases/(?<release>${lib.replaceStrings ["."] ["[.]"] series}[.][0-9]+[.][0-9]+)/yugabyte-(?<version>[0-9.]+-b[0-9]+)-linux-x86_64[.]tar[.]gz'
        if ($found | is-empty) {
          error make --unspanned {msg: "Found no YugabyteDB ${series} release archive."}
        }
        exec ${lib.getExe pkgs.nix-update} --flake ${package.pname} --version ($found | first | get version) --custom-dep src-x86_64-linux --custom-dep src-aarch64-linux
      '';
    };
  };
}
