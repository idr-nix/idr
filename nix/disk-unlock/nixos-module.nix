top: {lib, ...}: {
  key = toString ./nixos-module.nix;

  imports =
    [../preset/network/physical.nix]
    ++ map (path: lib.modules.importApply path top) [
      ./client.nix
      ./server.nix
    ];
}
