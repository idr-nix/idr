top: {lib, ...}: let
  importTestModule = path: {
    # Catalog consumers can import both base and its individual modules.
    key = toString path;
    imports = [(lib.modules.importApply path top)];
  };
in {
  # Projects import the IDR framework. Its checks belong only to IDR's own flake.
  imports = lib.concatMap (directory: top.idr-lib.importModules directory top) [
    ../goose/checks
    ../glitchtip/checks
    ../forgejo/checks
    ../idr/certs/checks
    ../idr/deploy/checks
    ../idr/documentation/checks
    ../idr/files/checks
    ../idr/git-hooks/checks
    ../idr/modules/checks
    ../idr/packages/checks
    ../idr/qemu/checks
    ../idr/roles/checks
    ../idr/search/checks
    ../idr/sops/checks
    ../nginx/checks
    ../secrets/checks
  ];

  flake.modules.nixosTest = {
    base = importTestModule ./base.nix;
    direnv = importTestModule ./direnv.nix;
    disk-storage = importTestModule ./disk-storage.nix;
    kvm-clock = importTestModule ./kvm-clock.nix;
    nix = importTestModule ./nix.nix;
    nix-store = importTestModule ./nix-store.nix;
    operator = importTestModule ./operator.nix;
    ssh-git = importTestModule ./ssh-git.nix;
  };
}
