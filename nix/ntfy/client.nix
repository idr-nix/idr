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
  client = config.idr.ntfy-client.${name};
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
      alertmanagerWebhook = topic:
        assert lib.assertMsg (token != null) "Give ntfy client ${name} a user and a token for Alertmanager.";
        assert lib.assertMsg (builtins.match "[-_A-Za-z0-9]{1,64}" topic != null) "Use a single ntfy topic for Alertmanager client ${name}."; {
          url = "http://${client.host}:${toString client.port}/";
          http_config.authorization.credentials_file = client.token;
          send_resolved = true;
          # Alertmanager interprets rendered fields as YAML. Quote even
          # literal topics such as 'on'. ntfy drops the subscription if
          # the Web Push JSON exceeds 3993 bytes. Leave room for the
          # title, URL and metadata. An escaped rune can take six bytes.
          payload = {
            topic = builtins.toJSON topic;
            title = ''{{ printf "%s %.80s (%d)" (toUpper .Status) .GroupLabels.alertname (len .Alerts) | toJson }}'';
            message = ''
              {{- $lines := list -}}
              {{- range .Alerts -}}
                {{- $who := or .Labels.machine .Labels.instance .Labels.source .Labels.alertname -}}
                {{- $lines = append $lines (printf "%s %s: %s" .Status $who (or .Annotations.summary .Labels.alertname)) -}}
              {{- end -}}
              {{- $text := join "\n" $lines | printf "%.960s" -}}
              {{- $json := toJson $text -}}
              {{- if gt (len $json) 2800 -}}
                {{- printf "%.450s…" $text | toJson -}}
              {{- else -}}
                {{- $json -}}
              {{- end -}}
            '';
          };
        };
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
    idr.secrets-restarts = lib.optional (token != null && client.onChange == "restart") file.restartTarget;
    idr.secrets-reloads = lib.mkIf (token != null && client.onChange == "reload") [file.reloadTarget];
    systemd.service.serviceConfig.SupplementaryGroups = lib.optional (token != null) file.group;
  };
}
