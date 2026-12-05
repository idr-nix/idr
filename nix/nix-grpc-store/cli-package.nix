# The nix-grpc-store command, with what it runs. `nix` is the Nix whose
# plugin it relies on: the machine's own, which loads the plugin by its
# configuration, or a wrapped one that loads it itself. `profiles`, when
# given, is the file of profiles that it reads unless NIX_GRPC_STORE_PROFILES
# names another.
{
  lib,
  pkgs,
  callPackage,
  writers,
  openssl,
  nix,
  nixCommand ? "nix",
  profiles ? null,
}: let
  login = callPackage ../oidc-tokens/login {};
  generator = import ./profiles.nix {inherit lib;};
in
  (writers.writeNuBin "nix-grpc-store" {
    makeWrapperArgs =
      [
        "--prefix"
        "PATH"
        ":"
        (lib.makeBinPath [openssl login nix])
        "--set-default"
        "NIX_GRPC_NIX"
        nixCommand
      ]
      ++ lib.optionals (profiles != null) ["--set-default" "NIX_GRPC_STORE_PROFILES" profiles];
  } (builtins.readFile ./cli.nu))
  .overrideAttrs (old: {
    passthru =
      (old.passthru or {})
      // {
        # The command with these profiles, given as
        # `idr.nix-grpc-store.client.profiles` takes them, with paths
        # rather than runtime secrets.
        withProfiles = given:
          callPackage ./cli-package.nix {
            inherit nix nixCommand;
            profiles = generator.file pkgs given;
          };
      };
  })
