top: {
  lib,
  pkgs,
  config,
  idrSsh,
  idrNu,
  ...
}: let
  scripts = ../../scripts;
  deployRs = import ./deploy-rs.nix {
    inherit (top) inputs;
    inherit (pkgs.stdenv.hostPlatform) system;
  };
  # Demarcated output pipes the remote activation through deploy, which exits
  # when activation fails and so interrupts the machine's automatic rollback.
  flags = ["--no-demarcate-output"] ++ lib.optional (!config.idr.deploy.rollbackSucceeded) "--rollback-succeeded=false";
  deploy = pkgs.symlinkJoin {
    name = "deploy-rs";
    paths = [deployRs.package];
    nativeBuildInputs = [pkgs.makeWrapper];
    postBuild = ''
      wrapProgram $out/bin/deploy --add-flags ${lib.escapeShellArg (toString flags)}
    '';
  };

  idr-unlock-disks =
    pkgs.writers.writeNuBin "idr-unlock-disks" {
      makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.coreutils pkgs.nix pkgs.sops idrSsh])];
    } ''
      source ${scripts}/idr-unlock-disks.nu
    '';

  idr-etcd-retire =
    pkgs.writers.writeNuBin "idr-etcd-retire" {
      makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.nix idrSsh])];
    } ''
      source ${scripts}/idr-etcd-retire.nu
    '';

  idr-copy-extra-files =
    pkgs.writers.writeNuBin "idr-copy-extra-files" {
      makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.coreutils pkgs.nix pkgs.sops idrSsh pkgs.openssh])];
    } ''
      source ${scripts}/idr-copy-extra-files.nu
    '';

  idr-anywhere =
    pkgs.writers.makeScriptWriter {
      interpreter = "${lib.getExe idrNu} --no-config-file";
      makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.coreutils pkgs.gitMinimal pkgs.nix pkgs.sops idrSsh pkgs.sshpass pkgs.nixos-anywhere])];
    } "/bin/idr-anywhere" ''
      source ${scripts}/idr-anywhere.nu
    '';

  idr-mk-images = pkgs.writeShellApplication {
    name = "idr-mk-images";
    runtimeInputs = [pkgs.coreutils pkgs.flock];
    text =
      lib.optionalString pkgs.stdenv.hostPlatform.isDarwin ''
        export IDR_IMAGE_BUILD_VM=${lib.escapeShellArg (lib.getExe top.self.packages.${pkgs.stdenv.hostPlatform.system}.idr-qemu-image-build-vm-launcher)}
      ''
      + ''
        exec ${lib.getExe idrNu} -n --no-std-lib --no-history ${scripts}/idr-mk-images.nu "$@"
      '';
  };
in {
  options.idr.deploy.rollbackSucceeded = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = ''
      Whether `deploy` also tries to roll back earlier successful profiles
      when an activation fails, as deploy-rs does by default. Otherwise
      they keep their new generation, even on the same machine.
    '';
  };

  config = {
    commands = [
      {
        name = "idr-mk-images";
        package = idr-mk-images;
        help = "Create or reuse disk images for a machine";
      }
      {
        name = "idr-unlock-disks";
        package = idr-unlock-disks;
        help = "Unlock a machine's disks over SSH";
      }
      {
        name = "idr-etcd-retire";
        package = idr-etcd-retire;
        help = "Remove a retired host member through the etcd membership coordinator";
      }
      {
        name = "idr-anywhere";
        package = idr-anywhere;
        help = "Install a deploy node using nixos-anywhere";
      }
      {
        name = "idr-copy-extra-files";
        package = idr-copy-extra-files;
        help = "Copy post-format files to a running machine";
      }
      {
        name = "deploy";
        package = deploy;
        help = "Deploy machine configurations";
      }
    ];
    packages = [pkgs.qemu];
  };
}
