top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  cfg = config.idr.mesh;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  run = lib.getExe (pkgs.callPackage ./. {});
  settings =
    import ./settings.nix {
      inherit lib pkgs;
      inherit (cfg) startupCheck;
    }
    cfg.healthChecks;
  report = name: "/run/idr-mesh-readiness/${name}/status.json";
  wrap = name: original: let
    parts = builtins.match "[[:space:]]*([-:!+]*)(.*)" (toString original);
    flags = builtins.elemAt parts 0;
    # builtins.match drops string context: keep the program in the closure.
    command = lib.addContextFrom (toString original) (builtins.elemAt parts 1);
  in
    if command == ""
    then ""
    else assert lib.assertMsg (builtins.match "[@|].*" command == null) "The readiness checks of ${name} need a foreground executable. Use a wrapper for an ExecStart that requests a shell or a custom argv[0]."; "${flags}${run} launch ${settings} -- ${command}";
in {
  _class = "service";
  config = lib.mkIf (cfg.enable && cfg.healthChecked) {
    # Wrap the final command including a direct ExecStart override. Preserve
    # service-manager execution flags and substitutions, and leave start
    # pre/post steps, signals and the main PID under systemd's control.
    systemd.service = {name, ...}: {
      options.serviceConfig = lib.mkOption {
        apply = service:
          service
          // {
            ExecStart = assert lib.assertMsg (builtins.elem (service.Type or "simple") ["simple" "exec" "notify" "notify-reload" "dbus" "idle"]) "The readiness checks of ${name} require a foreground service."; let
              commands = lib.toList service.ExecStart;
            in
              if lib.all (c: c == "") commands
              then ["${run} watch ${settings} /run/idr-network/ready/${name}"]
              else map (wrap name) commands;
          };
      };
      config.serviceConfig = lib.mkMerge [
        # The report is root's, whatever the workload's runtime directories are.
        {
          ExecStartPre = lib.mkBefore ["+${run} prepare ${report name}"];
          OpenFile = ["${report name}:idr-mesh-readiness"];
        }
        (lib.mkIf (cfg.startupCheck != null) {
          Type = "notify";
          NotifyAccess = "all";
        })
        (lib.mkIf (cfg.rolling.enable && cfg.startupCheck == null) {
          Type = lib.mkOverride 999 (
            if config.notificationProtocol.systemd
            then "notify"
            else "exec"
          );
        })
      ];
    };
  };
}
