{
  top,
  instance,
  index,
  url,
}: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkIf;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  mesh = config.idr.mesh;
  singleton = mesh.singleton.enable;
  ready = pkgs.writers.writeNu "sonarqube-ready" ''
    def main [url: string] {
      let state = ^${lib.getExe pkgs.curl} -q --globoff --noproxy '*' --silent --fail --max-time 2 $url | from json
      if $state.status != "UP" { exit 1 }
    }
  '';
in {
  _class = "service";
  key = toString ./ha.nix;

  config = lib.mkMerge [
    (lib.optionalAttrs (options ? idr.stateDirectories) {
      idr.stateDirectories.default = "/var/lib/private/${instance}";
    })
    {
      assertions = [
        {
          assertion = (config.idr.dataDirs.default.path or null) != null;
          message = "Set idr.dataDirs.default.path of ${config.systemd.unitName} to a local directory for SonarQube's index and logs.";
        }
        {
          assertion = !singleton || mesh.enable;
          message = "SonarQube singleton ${config.systemd.unitName} needs an enabled mesh to fence the active server's database connections.";
        }
      ];

      systemd.service.serviceConfig = {
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        LimitNOFILE = mkDefault 131072;
        LimitNPROC = mkDefault 8192;
        TasksMax = mkDefault 8192;
        # A different candidate may have advanced the database since this
        # server last ran. Only the external database holds authoritative data.
        ExecStartPre =
          lib.optional singleton "${pkgs.coreutils}/bin/rm --recursive --force --one-file-system --preserve-root=all -- ${index}"
          ++ ["${pkgs.coreutils}/bin/mkdir --parents --mode=0700 -- ${index}"];
      };

      idr.mesh = mkIf mesh.enable {
        healthChecks.ready = {
          exec = [(toString ready) "${url}/api/system/status"];
          timeoutSeconds = mkDefault 3;
        };
        # Give a new owner time to reindex before yielding its lease.
        singleton.healthTimeoutSeconds = mkIf singleton (mkDefault 900);
      };
    }
  ];
}
