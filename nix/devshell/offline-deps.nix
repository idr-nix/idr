{
  lib,
  pkgs,
  idr,
  project ? idr,
}: let
  inherit (pkgs.stdenv.hostPlatform) system;
  idrPackages = idr.packages.${system};
  projectPackages = project.packages.${system};
  closure = name: paths:
    pkgs.linkFarm name {
      dependencies = pkgs.writeClosure paths;
    };
in
  {
    # Project catalogs and option JSON build locally from these inputs.
    documentation-inputs = closure "idr-offline-documentation-inputs" (
      [
        idr.idr.optionDocs.${system}
        pkgs.stdenvNoCC
        (lib.getDev pkgs.sqlite)
        (lib.getBin pkgs.nix)
        pkgs.nushell
        (pkgs.nixosOptionsDoc {options = {};}).optionsJSON.inputDerivation
      ]
      ++ lib.optional (idrPackages ? idr-docs) idrPackages.idr-docs.generator
      # Documentation packages include these manuals of IDR's inputs.
      ++ lib.optionals (idrPackages ? idr-docs) (builtins.attrValues idrPackages.idr-docs.inputManuals)
    );
    # Built from the project source, unlike the IDR-only bundles above.
    documentation-tools = closure "idr-offline-documentation-tools" (
      builtins.attrValues (projectPackages.default.passthru.tools or {})
    );
  }
  // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux (let
    machine = idr.nixosConfigurations."example-${system}";
    build = machine.config.system.build;
    installer = idr.packages.${system}.idr-qemu-installer;
  in {
    nixos-image = closure "idr-offline-nixos-image" (
      [installer idr.packages.${system}.idr-qemu-firmware]
      ++ installer.offlineDependencies
    );
    example-machine = closure "idr-offline-example-machine" (
      [
        build.toplevel
        build.toplevel.inputDerivation
        build.diskoImagesScript
        (lib.getDev machine.pkgs.buildPackages.kmod)
      ]
      ++ lib.optional (build ? idrQemu) build.idrQemu
    );
  })
