# A client gets its active secret key locally or on its mesh peer.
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
  identity =
    if local
    then "svc-${config.systemd.unitName}--rustfs-${name}"
    else secretKey.source.identity;
  # A reload cannot replace an environment variable. Publish the
  # access key and its secret as one AWS shared credentials file.
  credentials = top.idr-lib.secretFrom "${identity}-credentials" {
    secrets.KEY = secretKey;
    exec = pkgs.writers.writeNu "rustfs-client-credentials" ''
      let key = $env.KEY | str replace --regex '\n$' ""
      if ($key =~ '[\r\n]') { error make {msg: "An AWS credentials file needs a single-line secret key"} }
      ['[default]' ("aws_access_key_id = " + ${builtins.toJSON client.accessKey}) ("aws_secret_access_key = " + $key)] | str join "\n"
    '';
  };
  secretKey = config.idr.secrets."rustfs-${name}";
  local = client.meshId == null;
  host =
    if local
    then "localhost"
    else "${server.id}.mesh";
  endpoint = "http://${host}:${toString server.port}";
in {
  _class = "service";
  key = "${toString ./client.nix}#${
    if local
    then server.unit
    else server.id
  }#${name}";

  imports =
    [
      (lib.modules.importApply ./client-options.nix top)
    ]
    ++ lib.optional (!local) server.peer;

  config = {
    assertions = [
      {
        assertion = local || (client.psk ? source && client.secretKey ? source);
        message = "idr.rustfs.clients.${name}.module needs a psk and keys that carry their sources, as the secrets of idr.secrets do: the client's machine provides them too.";
      }
      {
        assertion = local || (config.idr.mesh.enable && config.idr.mesh.id == client.meshId);
        message = "idr.rustfs.clients.${name}.module is for the service with the mesh ID ${toString client.meshId}.";
      }
      {
        assertion = !local || config.idr.network.namespace == server.namespace;
        message = "The local RustFS client ${name} must share the server's network namespace. Set idr.network.join.";
      }
    ];

    idr.rustfs-client.${name} = {
      inherit host endpoint secretKey;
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

    idr.secrets."rustfs-${name}" =
      if local
      then client.secretKey
      else top.idr-lib.secretSourceOf client.secretKey;
    idr.secrets-used = lib.optional reload credentials;
    idr.secrets-restarts = lib.mkIf (!reload) [secretKey.restartTarget];
    idr.secrets-reloads = lib.mkIf reload [credentials.reloadTarget];
    systemd.service.restartTriggers = lib.mkIf (!reload && client.rotating) [client.accessKey];
    systemd.service.serviceConfig.SupplementaryGroups = lib.optional (!local || !reload) secretKey.group ++ lib.optional reload credentials.group;
  };
}
