pkgs: {
  config,
  copyToRoot ? [],
  package ? pkgs.nix-snapshotter,
}: let
  file = pkgs.writeText "image-config.json" (builtins.toJSON config);
  closure = pkgs.closureInfo {rootPaths = [file] ++ copyToRoot;};
  paths = pkgs.writeText "copy-to-root.json" (builtins.toJSON copyToRoot);
  archive =
    pkgs.runCommand "nix-image.tar" {
      passthru = {
        idrImageClosure = closure;
        imageTag = builtins.substring 0 32 (baseNameOf (builtins.unsafeDiscardStringContext archive.outPath));
        image = "nix:0${builtins.unsafeDiscardStringContext archive.outPath}";
      };
    } ''
      ${package}/bin/nix2container build --config ${file} --closure ${closure}/store-paths \
        --copy-to-root ${paths} "$out"
    '';
in
  archive
