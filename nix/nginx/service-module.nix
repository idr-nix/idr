top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.nginx;
  settings = import ./settings.nix {
    inherit lib;
    inherit (top) idr-lib;
  };
  inherit (settings.generate cfg.settings) text secrets;
  missing = lib.attrNames (lib.filterAttrs (_: server:
    !lib.any (listen: listen ? value && listen.value != "") (lib.attrValues (server.listen or {})))
  (cfg.settings.http.server or {}));

  runtime = "idr-nginx-${config.systemd.unitName}";
  command = [(lib.getExe' cfg.package "nginx") "-e" "stderr" "-g" "daemon off; pid nginx.pid;"];
  argv = command ++ ["-p" "/run/${runtime}/" "-c" config.configData."nginx.conf".path];
  test = config.systemd.lib.escapeSystemdExecArgs (argv ++ ["-t"]);
  # nginx -t tolerates occupied ports because the running master owns its
  # listeners. On HUP a failed bind leaves the old workers in place.
  reload = pkgs.writers.writeNu "idr-nginx-reload" ''
    def main [master: int] {
      let children = $"/proc/($master)/task/($master)/children"
      let before = open --raw $children | split words
      ^${lib.getExe' pkgs.coreutils "kill"} -HUP $master
      # Single-process mode has no worker generations to observe.
      if ($before | is-empty) { return }
      for _ in 1..600 {
        sleep 50ms
        let current = open --raw $children | split words
        for child in ($current | where { $in not-in $before }) {
          let worker = try {
            open --raw $"/proc/($child)/cmdline" | str starts-with "nginx: worker process"
          } catch { false }
          if $worker { return }
        }
      }
      error make {msg: "Nginx did not start new workers after reload. Check the master process log."}
    }
  '';
  configuration = pkgs.writeTextFile {
    name = "nginx.conf";
    inherit text;
    checkPhase = lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''
      ${pkgs.writers.writeNu "idr-nginx-validate" (builtins.readFile ./validate.nu)} ${lib.escapeShellArgs command} -p "$TMPDIR/" -c "$target" -t
    '';
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    (lib.modules.importApply ./exporter.nix {inherit pkgs runtime;})
  ];

  options.idr.nginx = {
    package = lib.mkPackageOption pkgs "nginx" {};
    settings = lib.mkOption {
      inherit (settings) type;
      default = {};
      description = ''
        Nginx directives and blocks. Each occurrence has a name for merging.
        A single argument expression sets `default.value`. Set `priority`
        to order statements, and `_args` for explicit block arguments.
        A secret supplies the path of its file.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = missing == [];
        message = "Set listen explicitly on ${lib.concatStringsSep ", " missing} under idr.nginx.settings.http.server to avoid an implicit wildcard listener.";
      }
    ];

    idr.nginx.settings = {
      events.worker_connections = lib.mkDefault 1024;
      error_log = lib.mkDefault "stderr";
      include.modules = lib.mkIf (cfg.package.dynamicModules or [] != []) {
        priority = lib.mkDefault 0;
        value = lib.mkDefault "${cfg.package}/etc/nginx/dynamic-modules.conf";
      };
      http = {
        include.mimeTypes = lib.mkDefault "${cfg.package}/conf/mime.types";
        access_log = lib.mkDefault false;
      };
    };

    idr.secrets-used = secrets;
    idr.secrets-reloads = lib.unique (map (secret: secret.reloadTarget) secrets);
    configData."nginx.conf".source = configuration;
    process.argv = argv;
    systemd.service = {
      reloadTriggers = [configuration];
      serviceConfig = {
        Type = "exec";
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0700";
        SupplementaryGroups = lib.sort lib.lessThan (lib.unique (map (secret: secret.group) secrets));
        AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
        ExecStartPre = [test];
        ExecReload = [test "${reload} $MAINPID"];
        KillSignal = "SIGQUIT";
        KillMode = "mixed";
      };
    };
  };
}
