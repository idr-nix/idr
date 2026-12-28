top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.rspamd;
  mesh = config.idr.mesh;
  inherit (config.idr.network) namespace;
  unit = config.systemd.unitName;

  clients = lib.attrValues cfg.clients;
  peers = lib.filter (client: client.meshId != null && client.psk != null) clients;
in {
  options.idr.rspamd.clients = mkOption {
    type = types.attrsOf (types.submodule ({name, ...}: let
      client = cfg.clients.${name};
      endpoint =
        if client.meshId == null
        then "local-${unit}"
        else mesh.id;
    in {
      options = {
        meshId = mkOption {
          type = types.nullOr (types.strMatching "[0-9a-f]{12}");
          default = null;
          description = "Mesh ID of the application. Omit it and psk for a client in the server's network namespace.";
        };
        psk = mkOption {
          type = types.nullOr top.idr-lib.types.secret;
          default = null;
          description = "WireGuard preshared key shared with the application.";
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = "Module providing idr.rspamd-client.<name> to any service that scans mail. With meshId and psk, it also declares the mesh peer.";
        };
        kumomtaModule = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = ''
            Module for a KumoMTA service that scans each SMTP transaction and
            acts on the verdict. It includes `module` and registers KumoMTA's
            only `smtp_server_data` handler. A policy with a handler of its
            own uses `module` instead and scans at the client's `url`.
          '';
        };
      };
      config = {
        module = lib.modules.importApply ./client.nix {
          inherit name endpoint;
          inherit (client) meshId;
          server = {
            inherit namespace;
            inherit (cfg) port;
            inherit (mesh) id;
            peer = mesh.peers.${client.meshId}.module or (throw "Enable the mesh on ${unit} and set idr.rspamd.clients.${name}.psk for this mesh client.");
          };
        };
        kumomtaModule = {
          _class = "service";
          key = "${toString ./kumomta.nix}#${endpoint}#${name}";
          imports = [client.module ./kumomta.nix];
          config.idr.rspamd-kumomta.client = name;
        };
      };
    }));
    default = {};
    description = "Applications that may scan mail with this service. The scan port has no authentication: every service in a client's network namespace can use it.";
  };

  config = {
    assertions = [
      {
        assertion = lib.all (client: (client.meshId == null) == (client.psk == null)) clients;
        message = "Set meshId and psk together for each mesh client of Rspamd service ${unit}.";
      }
      {
        assertion = peers == [] || (mesh.enable && lib.all (client: client.meshId != mesh.id) peers);
        message = "Rspamd service ${unit} needs an enabled mesh ID distinct from its mesh clients.";
      }
    ];

    idr.secrets-used = map (client: client.psk) peers;
    idr.mesh.peers = lib.mkIf mesh.enable (lib.mkMerge (map (client: {
        ${client.meshId} = {
          inherit (client) psk;
          inbound.rspamd = {
            proto = "tcp";
            inherit (cfg) port;
          };
        };
      })
      peers));
  };
}
