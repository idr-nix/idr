top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [
    ./checks/evaluation.nix
    ./checks/portal.nix
    ./checks/ldap.nix
    ./checks/oidc.nix
    ./checks/public-url.nix
    ./checks/replicas.nix
  ];

  # Not in idr.packages: its version follows nixpkgs' authelia.
  perSystem = {pkgs, ...}: {
    packages.authelia-ldap = pkgs.callPackage ./package.nix {};
  };

  flake.modules.service.authelia = lib.modules.importApply ./service-module.nix top;
  flake.modules.service.authelia-client = lib.modules.importApply ./client.nix top;
}
