top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (config.idr) mesh;
  cfg = config.idr.grafana-image-renderer;
  unit = config.systemd.unitName;
  clients = lib.attrValues cfg.clients;
  protocol =
    if cfg.settings.server ? certificate-file
    then "https"
    else "http";
in {
  _class = "service";
  key = toString ./clients.nix;

  options.idr.grafana-image-renderer.clients = mkOption {
    default = {};
    description = "Grafana services that can request renders. Each client grants the renderer access to its own HTTP port.";
    type = types.attrsOf (types.submodule ({name, ...}: let
      client = cfg.clients.${name};
    in {
      options = {
        meshId = mkOption {
          type = types.strMatching "[0-9a-f]{12}";
          description = "Grafana's mesh ID.";
        };
        psk = mkOption {
          type = top.idr-lib.types.secret;
          description = "WireGuard preshared key shared with Grafana.";
        };
        token = mkOption {
          type = top.idr-lib.types.secret;
          description = "A private token shared with Grafana for render requests and for signing Grafana's render sessions.";
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = "Module to import alongside Grafana. It supplies the mesh grants and rendering settings.";
        };
      };
      config.module = {config, ...}:
        assert lib.assertMsg mesh.enable "Enable the mesh on renderer ${unit} to import Grafana client ${name}."; {
          _class = "service";
          key = "${toString ./clients.nix}#${mesh.id}#${name}";
          imports = [mesh.peers.${client.meshId}.module];
          assertions = [
            {
              assertion = config.idr.mesh.enable && config.idr.mesh.id == client.meshId && config.idr.mesh.ipv6Prefix == mesh.ipv6Prefix;
              message = "Give Grafana the mesh ID and cluster declared by idr.grafana-image-renderer.clients.${name}.";
            }
          ];
          idr.mesh.peers.${mesh.id}.inbound.grafana = {
            proto = "tcp";
            port = config.idr.grafana.port;
          };
          idr.secrets.renderer-token = top.idr-lib.secretSourceOf client.token;
          idr.grafana.settings.rendering = {
            server_url = "${protocol}://${mesh.id}.mesh:${toString cfg.port}/render";
            renderer_token = lib.mkDefault config.idr.secrets.renderer-token;
            # A replica on the previous token cannot verify a new render JWT.
            callback_url = lib.mkDefault config.idr.grafana.renderCallback;
          };
        };
    }));
  };

  config = {
    assertions = [
      {
        assertion = clients == [] || (mesh.enable && lib.all (c: c.meshId != mesh.id) clients);
        message = "Give renderer ${unit} its own mesh ID, distinct from those of its Grafana clients.";
      }
    ];
    idr.secrets-used = map (client: client.psk) clients;
    idr.mesh.peers = lib.mkIf mesh.enable (lib.mkMerge (map (client: {
        ${client.meshId} = {
          inherit (client) psk;
          inbound.render = {
            inherit (cfg) port;
            proto = "tcp";
          };
        };
      })
      clients));
  };
}
