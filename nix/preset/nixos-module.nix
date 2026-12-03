top: moduleArgs @ {
  inputs,
  config,
  pkgs,
  lib,
  ...
}: let
  cfg = config.idr.preset;
in {
  key = toString ./nixos-module.nix;

  imports =
    [./network/physical.nix]
    ++ top.idr-lib.importApplyAll top [
      ./impermanence/impermanence.nix
      ./loopback/loopback.nix
      ./base/base.nix
    ];
}
