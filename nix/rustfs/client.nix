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
  systemdPackage,
  ...
}: let
  reload = config.idr.rustfs-client.${name}.onChange == "reload";
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  # A reload cannot replace an environment variable. Publish the
  # access key and its secret as one AWS shared credentials file.
  credentials = top.idr-lib.secretFrom "${secretKey.source.identity}-credentials" {
    secrets.KEY = secretKey;
    exec = pkgs.writers.writeNu "rustfs-client-credentials" ''
      let key = $env.KEY | str replace --regex '\n$' ""
      if ($key =~ '[\r\n]') { error make {msg: "An AWS credentials file needs a single-line secret key"} }
      ['[default]' ("aws_access_key_id = " + ${builtins.toJSON client.accessKey}) ("aws_secret_access_key = " + $key)] | str join "\n"
    '';
  };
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
      environment =
        {
          AWS_ENDPOINT_URL = endpoint;
          AWS_REGION = server.region;
        }
        // (
          if reload
          then {AWS_SHARED_CREDENTIALS_FILE = toString credentials.path;}
          else {AWS_ACCESS_KEY_ID = client.accessKey;}
        );
    };

    idr.secrets."rustfs-${name}" = top.idr-lib.secretSourceOf client.secretKey;
    idr.secrets-used = lib.optional reload credentials;
    idr.secrets-restarts = lib.mkIf (!reload) [secretKey.restartTarget];
    idr.secrets-reloads = lib.mkIf reload [credentials.reloadTarget];
    systemd.service.restartTriggers = lib.mkIf (!reload && client.rotating) [client.accessKey];
    systemd.service.serviceConfig.SupplementaryGroups = [secretKey.group] ++ lib.optional reload credentials.group;
  };
}
