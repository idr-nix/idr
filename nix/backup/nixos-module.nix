top: {lib, ...}: {
  key = toString ./nixos-module.nix;

  imports =
    [top.self.modules.nixos.network]
    ++ map (file: lib.modules.importApply file top) [
      ./client.nix
      ./server.nix
      ./snapshots.nix
    ];
}
