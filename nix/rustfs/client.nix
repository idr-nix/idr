# A service that uses a RustFS service as one of its clients: it peers with
# the members on the mesh and gets the secret key of its access key as a
# secret of its own.
{
  top,
  name,
  client,
  server,
}: {
  config,
  lib,
  ...
}: let
  secretKey = config.idr.secrets."rustfs-${name}";
  endpoint = "http://${server.id}.mesh:${toString server.port}";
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
        assertion = client.psk ? source && client.secretKey ? source;
        message = "idr.rustfs.clients.${name}.module needs a psk and keys that carry their sources, as the secrets of idr.secrets do: the client's machine provides them too.";
      }
      {
        assertion = config.idr.mesh.id == client.meshId;
        message = "idr.rustfs.clients.${name}.module is for the service with the mesh ID ${client.meshId}, not ${config.idr.mesh.id}.";
      }
    ];

    idr.rustfs-client.${name} = {
      inherit endpoint secretKey;
      host = "${server.id}.mesh";
      inherit (server) port region;
      inherit (client) accessKey;
      environment = {
        AWS_ENDPOINT_URL = endpoint;
        AWS_REGION = server.region;
        AWS_ACCESS_KEY_ID = client.accessKey;
      };
    };

    idr.secrets."rustfs-${name}" = top.idr-lib.secretSourceOf client.secretKey;
    idr.secrets-restarts = [secretKey.restartTarget];
    systemd.service.serviceConfig.SupplementaryGroups = [secretKey.group];
  };
}
