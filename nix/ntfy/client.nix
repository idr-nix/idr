{
  top,
  name,
  meshId,
  token,
  server,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  local = meshId == null;
  endpoint =
    if local
    then "local-${server.unit}"
    else server.id;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  key = "ntfy-${name}";
  file = config.idr.secrets.${key};
  inherit (config.idr.ntfy-client.${name}) onChange;
in {
  _class = "service";
  key = "${toString ./client.nix}#${endpoint}#${name}";
  imports = [(lib.modules.importApply ./client-options.nix top)] ++ lib.optional (!local) server.peer;
  config = {
    assertions = [
      {
        assertion = local || (config.idr.mesh.enable && config.idr.mesh.id == meshId);
        message = "Enable the application mesh ID declared by idr.ntfy.clients.${name}.";
      }
      {
        assertion = !local || config.idr.network.namespace == server.namespace;
        message = "Set idr.network.join on the ntfy client ${name} to share the server's namespace.";
      }
    ];
    idr.ntfy-client.${name} = {
      host =
        if local
        then "localhost"
        else "${server.id}.mesh";
      inherit (server) port;
      token =
        if token == null
        then null
        else file;
    };
    idr.secrets = lib.mkIf (token != null) {
      ${key} = {
        secrets.TOKEN =
          if local
          then token
          else top.idr-lib.secretSourceOf token;
        exec = pkgs.writers.writeNu "ntfy-token" (builtins.readFile ./token.nu);
      };
    };
    idr.secrets-restarts = lib.optional (token != null && onChange == "restart") file.restartTarget;
    idr.secrets-reloads = lib.mkIf (token != null && onChange == "reload") [file.reloadTarget];
    systemd.service.serviceConfig.SupplementaryGroups = lib.optional (token != null) file.group;
  };
}
