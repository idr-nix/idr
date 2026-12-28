top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.clamav;
  mesh = config.idr.mesh;
  clients = lib.attrValues cfg.clients;
  inherit (cfg) port;
in {
  _class = "service";
  key = toString ./clients.nix;
  imports = [./client.nix];

  options.idr.clamav.clients = mkOption {
    default = {};
    description = ''
      Mesh applications allowed to scan content with this ClamAV service over TCP.
      Use distinct client names across ClamAV services imported by the same application.
    '';
    type = types.attrsOf (types.submodule ({name, ...}: let
      client = cfg.clients.${name};
    in {
      options = {
        meshId = mkOption {
          type = types.strMatching "[0-9a-f]{12}";
          description = "Mesh ID of the application.";
        };
        psk = mkOption {
          type = top.idr-lib.types.secret;
          description = "WireGuard preshared key shared with this application.";
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = "Module for the application, providing its mesh peer and idr.clamav-client.<name>.";
        };
      };
      config.module = {config, ...}:
        assert lib.assertMsg mesh.enable "idr.clamav.clients.${name}.module needs idr.mesh.enable on the ClamAV service that declares this client."; {
          _class = "service";
          key = "${toString ./clients.nix}#${mesh.id}#${name}";
          imports = [./client.nix mesh.peers.${client.meshId}.module];
          assertions = [
            {
              assertion = config.idr.mesh.enable && config.idr.mesh.id == client.meshId && config.idr.mesh.ipv6Prefix == mesh.ipv6Prefix;
              message = "Use the application mesh ID and cluster declared by idr.clamav.clients.${name}.";
            }
          ];
          idr.clamav-client.${name} = {
            host = "${mesh.id}.mesh";
            inherit port;
          };
        };
    }));
  };

  config = {
    assertions = [
      {
        assertion = clients == [] || (mesh.enable && lib.all (c: c.meshId != mesh.id) clients);
        message = "Enable the mesh for ClamAV ${config.systemd.unitName} and give it a mesh ID distinct from its clients.";
      }
    ];
    idr.secrets-used = map (c: c.psk) clients;
    idr.mesh.peers = lib.mkIf mesh.enable (lib.mkMerge (map (c: {
        ${c.meshId} = {
          inherit (c) psk;
          inbound.clamav = {
            proto = "tcp";
            inherit port;
          };
        };
      })
      clients));
  };
}
