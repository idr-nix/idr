# Runtime key changes request ordinary restarts. After a failed admission
# the unit text can still be current, so a retry of staged definitions
# alone cannot deliver these credentials.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  unit = config.systemd.unitName;
  watches = client:
    lib.any (secret: lib.elem secret.restartTarget config.idr.secrets-restarts)
    [client.apiKey client.apiSecret client.credentials];
  clients = lib.filterAttrs (_: watches) (config.idr.livekit-client or {});
  # A consumer may load the pair, a single field or both fields under
  # arbitrary names. The public key ID identifies all three for an invocation.
  ids = lib.mapAttrs' (name: client:
    lib.nameValuePair "idr-livekit-${top.idr-lib.shortHash 16 name}" client.apiKey.path)
  clients;
  credentials =
    ids
    // lib.optionalAttrs ((config.idr.livekit.clients or {}) != {}) {
      livekit-keys = config.idr.secrets.livekit-keys.path;
    };
  enabled = config.idr.mesh.rolling.enable && credentials != {};
  result = "/run/idr-mesh-roll/${unit}/result.json";
  settings = pkgs.writers.writeJSON "livekit-retry.json" {
    inherit unit credentials result;
    systemctl = lib.getExe' systemdPackage "systemctl";
  };
in {
  _class = "service";
  key = toString ./retry.nix;

  config = {
    systemd.service.serviceConfig.LoadCredential = lib.mkIf enabled (lib.mapAttrsToList (id: path: "${id}:${path}") ids);
    idr.preset.units.livekit-retry.enable = false;
    systemd.paths = lib.optionalAttrs enabled {
      livekit-retry = {
        wantedBy = ["multi-user.target"];
        pathConfig.PathChanged = [result] ++ lib.attrValues credentials;
      };
    };
    systemd.services = lib.optionalAttrs enabled {
      livekit-retry = {
        description = "Reconcile a cancelled LiveKit credential restart of ${unit}";
        # A cancellation may have preceded installation of the watch.
        wantedBy = ["multi-user.target"];
        unitConfig = {
          ConditionPathExists = result;
          StartLimitIntervalSec = 0;
        };
        # Only a helper sharing the host mount namespace can read a running
        # invocation's systemd credentials.
        serviceConfig = top.idr-lib.hardening.hostMounts {
          Type = "exec";
          ExecStart = "${lib.getExe (pkgs.callPackage ./keys {})} retry ${settings}";
          Restart = "on-failure";
          RestartSec = 30;
          CapabilityBoundingSet = "CAP_DAC_READ_SEARCH";
          RestrictAddressFamilies = ["AF_UNIX"];
          RestrictNamespaces = true;
          SystemCallFilter = top.idr-lib.hardening.systemCallFilter;
        };
      };
    };
  };
}
