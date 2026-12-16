{
  config,
  lib,
  pkgs,
  ...
}: {
  options.idr.microvmGuest.guardActivation = lib.mkOption {
    internal = true;
    readOnly = true;
    type = lib.types.functionTo lib.types.package;
    default = {
      activation,
      activateProgram ? "${activation}/activate-rs",
    }: let
      guard = pkgs.writeShellScript "microvm-activate-${config.networking.hostName}" ''
        if ! ${pkgs.diffutils}/bin/cmp -s /run/current-system/etc/idr-microvm-identity ${config.environment.etc."idr-microvm-identity".source}; then
          printf '%s\n' ${lib.escapeShellArg "Refusing to deploy ${config.networking.hostName}: the target is not this MicroVM."} >&2
          exit 1
        fi
        exec ${lib.escapeShellArg activateProgram} "$@"
      '';
    in
      activation.overrideAttrs (old: {
        # deploy-rs changes the system profile before calling deploy-rs-activate.
        # Guard its entry point so SSH overrides cannot activate a guest on its host.
        postBuild =
          (old.postBuild or "")
          + ''
            rm "$out/activate-rs"
            ln -s ${guard} "$out/activate-rs"
          '';
      });
    description = "Makes deploy-rs' activation of this guest refuse every machine other than the guest. Takes the `activation` and optionally the `activateProgram` to run in place of its own.";
  };
}
