top: {lib, ...}: {
  imports = [./provision/flake-module.nix] ++ top.idr-lib.importApplyAll top [./checks/oidc.nix ./checks/service.nix];
  flake.modules.service.sonarqube = lib.modules.importApply ./service-module.nix top;

  perSystem = {
    pkgs,
    system,
    ...
  }: let
    sonarqubePkgs = import top.inputs.nixpkgs {
      inherit system;
      config.allowUnfreePredicate = p: lib.getName p == "sonarqube";
    };
  in {
    idr.packages.sonarqube = {
      package = sonarqubePkgs.callPackage ./package.nix {};
      update = pkgs.writers.writeNu "update-sonarqube" ''
        let version = http get --raw https://raw.githubusercontent.com/SonarSource/docker-sonarqube/master/community-build/Dockerfile
          | lines
          | parse 'ARG SONARQUBE_VERSION={version}'
          | first
          | get version
        exec ${lib.getExe pkgs.nix-update} --flake sonarqube --override-filename nix/sonarqube/package.nix --version $version
      '';
    };
  };

  idr.reminders.sonarqube-package = {
    description = ''
      Check whether nixpkgs ships SonarQube Community Build. If its server
      supports the module's Java version and installation layout, use it
      in nix/sonarqube/service-module.nix, remove nix/sonarqube/package.nix
      and its idr.packages entry, and run the SonarQube checks.
      Otherwise check the announced retirement of ZIP releases at
      https://docs.sonarsource.com/sonarqube-community-build/server-update-and-maintenance/update/update#zip-instance
      and switch to the community image's installation tree when necessary.
    '';
    lastReviewedAt = 1798414137;
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };
}
