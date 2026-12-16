top: {lib, ...}: {
  key = toString ./nixos-module.nix;

  imports =
    [top.self.modules.nixos.network]
    ++ map (path: lib.modules.importApply path top) [
      ./client.nix
      ./server.nix
    ];
}
