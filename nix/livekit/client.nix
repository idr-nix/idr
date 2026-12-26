{
  top,
  name,
  client,
  server,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  keys = lib.getExe (pkgs.callPackage ./keys {});
  secrets = config.idr.secrets;
  host = "${server.id}.mesh";
  authority = "${host}:${toString server.port}";
  credentials = secrets."credentials-livekit-${name}";
  field = key: {
    secrets.PAIR = credentials;
    exec = pkgs.writers.writeNu "livekit-${key}" ''
      print --no-newline ($env.PAIR | from json | get ${key})
    '';
  };
in {
  _class = "service";
  key = "${toString ./client.nix}#${server.id}#${name}";
  imports = [
    (lib.modules.importApply ./client-options.nix top)
    server.peer
  ];

  config = {
    assertions = [
      {
        assertion = client.psk ? source && client.apiSecret ? source;
        message = "idr.livekit.clients.${name}.module needs sources for the PSK and API secret for the client's machine.";
      }
      {
        assertion = config.idr.mesh.id == client.meshId;
        message = "idr.livekit.clients.${name}.module requires mesh ID ${client.meshId} for the importing service.";
      }
    ];

    idr.mesh.peers.${server.id}.shared = ["livekit-keys"];
    idr.livekit-client.${name} = {
      inherit host credentials;
      inherit (server) port;
      serverId = server.id;
      url = "http://${authority}";
      wsUrl = "ws://${authority}";
      apiKey = secrets."key-livekit-${name}";
      apiSecret = secrets."secret-livekit-${name}";
    };

    idr.secrets = {
      "livekit-${name}" = top.idr-lib.secretSourceOf client.apiSecret;
      "previous-livekit-${name}" = {
        previousOf = secrets."livekit-${name}";
        retainFor = server.clientRetention;
      };
      "candidates-livekit-${name}" = {
        secrets = {
          CURRENT = secrets."livekit-${name}";
          PREVIOUS = secrets."previous-livekit-${name}";
        };
        exec = lib.escapeShellArgs [keys "client" name];
      };
      # Only the selector's file feeds applications. Staging a candidate on
      # this machine must not change any consumer's restart triggers.
      "selected-livekit-${name}".path = "/run/idr-livekit-client-${config.systemd.unitName}/${server.id}-${name}.json";
      "credentials-livekit-${name}" = {
        secrets.SNAPSHOT = secrets."selected-livekit-${name}";
        template = "$SNAPSHOT";
      };
      "key-livekit-${name}" = field "api_key";
      "secret-livekit-${name}" = field "api_secret";
    };
    systemd.service.serviceConfig.SupplementaryGroups =
      map (secret: secret.group) [credentials secrets."key-livekit-${name}" secrets."secret-livekit-${name}"];
  };
}
