top: {
  config,
  lib,
  name,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.livekit;
  mesh = config.idr.mesh;
  unit = config.systemd.unitName or name;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  program = lib.getExe (pkgs.callPackage ./keys {});
  names = lib.attrNames cfg.clients;
  current = config.idr.secrets.livekit-current;
  accepted = config.idr.secrets.livekit-keys;
  inputs = prefix: read:
    lib.listToAttrs (lib.imap0 (i: client: lib.nameValuePair "${prefix}${toString i}" (read client)) names);
  targets = inputs "CURRENT" (client: cfg.clients.${client}.apiSecret);
  previous = inputs "PREVIOUS" (client: config.idr.secrets."livekit-previous-${client}");
  runtime = "${unit}-livekit-activation";
  metrics = "/run/${runtime}/rotation.prom";
  loaded = "/run/${runtime}/loaded.json";
  lease = "livekit-activation";
  expected =
    if cfg.replicas.enable
    then cfg.replicas.count
    else 1;
  declaration = pkgs.writeText "livekit-clients.json" (builtins.toJSON {
    version = 1;
    inherit names expected;
    inherit (cfg.settings) port;
  });
  check = mesh.declarations.livekit-current.check;
  activation = pkgs.writeText "livekit-activation.json" (builtins.toJSON {
    version = 1;
    inherit expected;
    inherit (cfg.settings) port;
    inherit (cfg.rotation) clientRetention;
    inherit (mesh) id sharedDirectory;
    host = mesh.healthChecks.livekit.http.host;
    metrics =
      if config.idr.telemetry.collecting
      then metrics
      else null;
    lease = "/run/idr-mesh/leases/${lease}.json";
    check = lib.init check ++ [loaded];
  });
in {
  _class = "service";
  key = toString ./clients.nix;
  imports = [(lib.modules.importApply ./retry.nix top)];

  options.idr.livekit = {
    clients = mkOption {
      type = types.attrsOf (types.submodule ({name, ...}: let
        client = cfg.clients.${name};
      in {
        options = {
          meshId = mkOption {
            type = types.strMatching "[0-9a-f]{12}";
            description = "The mesh ID of the service that uses this LiveKit client.";
          };
          psk = mkOption {
            type = top.idr-lib.types.secret;
            description = "WireGuard preshared key shared by LiveKit and this client's service.";
          };
          apiSecret = mkOption {
            type = top.idr-lib.types.secret;
            description = "Random LiveKit signing secret of at least 32 bytes. Each value has a distinct API key ID.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = ''
              Module for the client's service to import. It configures the mesh
              peer and provides the endpoint and selected signing credentials
              under `idr.livekit-client.<name>`. The PSK and API secret must
              have sources the client's machine can read.
            '';
          };
        };
        config.module = lib.modules.importApply ./client.nix {
          inherit top name client;
          server = {
            inherit (mesh) id;
            peer = mesh.peers.${client.meshId}.module;
            inherit (cfg.settings) port;
            inherit (cfg.rotation) clientRetention;
          };
        };
      }));
      default = {};
      description = "Applications admitted to LiveKit, each with one managed API secret.";
    };
    rotation = {
      clientRetention = mkOption {
        type = types.ints.positive;
        default = 172800;
        description = "Seconds each client keeps its previous signing secret for use during a rollout.";
      };
      serverRetention = mkOption {
        type = types.ints.positive;
        default = 259200;
        description = "Seconds a server keeps a previous signing secret for existing tokens and reconnects.";
      };
    };
  };

  config = lib.mkIf (names != []) {
    assertions = [
      {
        assertion = lib.all (client: builtins.match "[a-zA-Z0-9_-]+" client != null) names;
        message = "idr.livekit.clients on ${unit} needs client names of letters, digits, underscores and dashes.";
      }
      {
        assertion = cfg.rotation.serverRetention >= cfg.rotation.clientRetention;
        message = "idr.livekit.rotation on ${unit} needs serverRetention at least as long as clientRetention.";
      }
    ];
    idr.secrets-used = lib.concatMap (client: [client.apiSecret client.psk]) (lib.attrValues cfg.clients);
    # Adding a client can renumber the generator's inputs. Keep the history
    # under the client's stable name.
    idr.secrets =
      lib.mapAttrs' (name: client:
        lib.nameValuePair "livekit-previous-${name}" {
          previousOf = client.apiSecret;
          retainFor = cfg.rotation.serverRetention;
        })
      cfg.clients
      // {
        livekit-current = {
          secrets = targets;
          exec = "${program} targets ${declaration}";
        };
        livekit-keys = {
          secrets = targets // previous;
          exec = "${program} server ${declaration}";
        };
      };
    idr.secrets-restarts = [accepted.restartTarget];
    idr.secrets-restarts-units.livekit-activation = [current.restartTarget];

    # The declaration tracks the keys the operator selected. Each member's
    # previous keys have independent deadlines and need not match.
    idr.mesh = {
      shared = ["livekit-keys"];
      declarations.livekit-current = {
        inherit lease;
        file = declaration;
        secrets = [current];
      };
      units = ["livekit-activation"];
    };
    idr.telemetry.metrics.livekit-rotation = {
      format = "prometheus";
      file = metrics;
    };
    # A proposal can finish while LiveKit is still waiting for its
    # address or Redis. The proposal unit runs after the main unit.
    systemd.service.serviceConfig.ExecStartPost = ["+${systemdPackage}/bin/systemctl --no-block restart idr-mesh-declare@${unit}.service"];
    # Only root can submit a proposal from the mesh's private drafts.
    idr.preset.units.livekit-activation.enable = false;
    systemd.services.livekit-activation = {
      description = "Activate LiveKit signing keys for ${unit}";
      wants = ["idr-secrets-for-${unit}.target"];
      after = ["idr-secrets-for-${unit}.target"];
      serviceConfig = top.idr-lib.hardening.service {
        DynamicUser = false;
        ReadWritePaths = ["/var/lib/idr-mesh"];
        RuntimeDirectory = runtime;
        LoadCredential = ["current:${current.path}"];
        # During a rolling restart the deployment's secrets can be newer
        # than this process. Validate the declaration of this invocation.
        ExecStartPre = lib.escapeShellArgs [(lib.head check) "seal" loaded declaration "%d/current"];
        ExecStart = "${program} activate ${activation}";
        Restart = "always";
        RestartSec = 5;
      };
    };
  };
}
