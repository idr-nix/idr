{pkgs}: let
  prepare = pkgs.buildPackages.writers.writeNu "prepare-containerd-image" (builtins.readFile ./prepare.nu);
in
  reference: archive:
    pkgs.runCommand "containerd-image" {
      inherit archive reference;
      closure = archive.idrImageClosure or "";
      arch = pkgs.stdenv.hostPlatform.go.GOARCH;
      nativeBuildInputs = [pkgs.skopeo pkgs.zstd];
    } ''${prepare}''
