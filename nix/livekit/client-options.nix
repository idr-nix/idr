top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  unit = config.systemd.unitName;
  service = "${unit}-livekit-client.service";
  runtime = "idr-livekit-client-${unit}";
  metrics = "/run/${runtime}/clients.prom";
  state = "nixos/${runtime}";
  shared = "${config.idr.mesh.sharedDirectory}/values";
  fresh = "${shared}/.fresh.json";
  entries =
    lib.mapAttrsToList (name: client: let
      inherit (config.idr) secrets;
      selected = secrets."selected-livekit-${name}";
    in {
      inherit name;
      candidates = secrets."candidates-livekit-${name}".path;
      active = "${shared}/${client.serverId}/livekit-keys.json";
      saved = "/var/lib/${state}/${baseNameOf selected.path}";
      selection = selected.path;
      reload = selected.reloadTarget;
      credentials = client.credentials.path;
    })
    config.idr.livekit-client;
  settings = pkgs.writers.writeJSON "livekit-client.json" {
    inherit entries fresh unit;
    metrics =
      if config.idr.telemetry.collecting
      then metrics
      else null;
    systemctl = lib.getExe' systemdPackage "systemctl";
  };
  # A rolling stop must not queue restarts of earlier boot targets through
  # this service's timer and path. Keep them watching while the app drains.
  watch.wantedBy = ["${unit}.service"];
  output = type: description:
    mkOption {
      inherit type description;
      readOnly = true;
    };
  file = output top.idr-lib.types.secret;
in {
  _class = "service";
  key = toString ./client-options.nix;
  imports = [
    top.self.modules.service.telemetry
    (lib.modules.importApply ./retry.nix top)
  ];

  options.idr.livekit-client = mkOption {
    type = types.attrsOf (types.submodule {
      options = {
        serverId = (output types.str "Mesh ID of the LiveKit service.") // {internal = true;};
        host = output types.str "Mesh hostname of the LiveKit service.";
        port = output types.port "LiveKit API and signaling port.";
        url = output types.str "HTTP URL of the LiveKit API.";
        wsUrl = output types.str "WebSocket URL for joining LiveKit rooms.";
        credentials = file ''
          Selected signing credentials together as JSON with `version` (1),
          `api_key` and `api_secret`. Read once for a consistent pair during
          rotation. A startup-only consumer can list the file's restart
          target in `idr.secrets-restarts`.
        '';
        apiKey = file "File containing the selected LiveKit API key ID.";
        apiSecret = file "File containing the selected LiveKit API secret.";
      };
    });
    default = {};
    description = "LiveKit clients imported by this service, keyed by client name.";
  };

  config = {
    idr.telemetry.metrics.livekit-clients = {
      format = "prometheus";
      file = metrics;
    };
    # A client can receive its new secret before even the first server
    # knows of the rotation.
    idr.telemetry.alerts.idr-livekit-clients.rules.IdrLivekitClientWaiting = {
      expr = lib.mkDefault ''time() - (idr_livekit_client_pending_since_seconds{source=${builtins.toJSON unit},endpoint="files"} > 0) > 10800'';
      annotations.summary = lib.mkDefault "LiveKit client {{ $labels.client }} of {{ $labels.source }} on {{ $labels.machine }} has waited over three hours for its key.";
    };

    # The selector reads the host's copy of mesh shared values and tells
    # the system manager when IDR needs to regenerate its secret files.
    idr.preset.units.livekit-client.enable = false;
    systemd.service = {
      requires = [service];
      after = [service];
    };
    systemd.services.livekit-client = {
      description = "Select LiveKit credentials for ${unit}";
      after = ["idr-secrets.service"];
      # A deployment can replace the generator during a selection.
      # Propagating that restart through this unit would restart the
      # application and block the generator behind its own rolling stop.
      wants = ["idr-secrets.service"];
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        Type = "oneshot";
        # Keep a requested application start pending if the last selection
        # has expired and the mesh has yet to confirm a replacement.
        Restart = "on-failure";
        RestartMode = "direct";
        RestartSec = "5s";
        ExecStart = "${lib.getExe (pkgs.callPackage ./keys {})} select ${settings}";
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0700";
        RuntimeDirectoryPreserve = true;
        StateDirectory = state;
        StateDirectoryMode = "0700";
        UMask = "0077";
        ProtectSystem = "strict";
        PrivateTmp = true;
        NoNewPrivileges = true;
        RestrictAddressFamilies = ["AF_UNIX"];
      };
    };
    systemd.paths.livekit-client =
      watch
      // {
        pathConfig.PathChanged = lib.unique ([fresh] ++ lib.concatMap (e: [e.active e.candidates]) entries);
      };
    systemd.timers.livekit-client =
      watch
      // {
        timerConfig = {
          OnUnitInactiveSec = "1min";
          AccuracySec = "10s";
        };
      };
  };
}
