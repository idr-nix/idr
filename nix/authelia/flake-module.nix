top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [
    ./checks/evaluation.nix
    ./checks/portal.nix
    ./checks/ldap.nix
    ./checks/oidc.nix
    ./checks/public-url.nix
    ./checks/replicas.nix
  ];

  perSystem = {pkgs, ...}: {
    idr.packages.authelia-ldap = {
      package = pkgs.callPackage ./package.nix {};
      update = pkgs.writers.writeNu "update-authelia-ldap" ''
        ^nix flake update nixpkgs
        ^nix build .#authelia-ldap
      '';
    };
  };

  flake.modules.service.authelia = lib.modules.importApply ./service-module.nix top;
}
