top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.pdns-recursor;
  mesh = config.idr.mesh;
  clients = lib.attrValues cfg.clients;
  port = cfg.settings.incoming.port;
  clientOptions = lib.modules.importApply ./client.nix top;
in {
  _class = "service";
  key = toString ./clients.nix;
  imports = [clientOptions];

  options.idr.pdns-recursor.clients = mkOption {
    default = {};
    description = ''
      Mesh applications allowed to query this resolver over TCP and UDP.
      Use distinct client names across resolvers imported by the same application.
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
          description = "Module for the application, providing its mesh peer and idr.pdns-recursor-client.<name>.";
        };
      };
      config.module = {config, ...}: {
        _class = "service";
        key = "${toString ./clients.nix}#${mesh.id}#${name}";
        imports = [clientOptions mesh.peers.${client.meshId}.module];
        assertions = [
          {
            assertion = config.idr.mesh.enable && config.idr.mesh.id == client.meshId && config.idr.mesh.ipv6Prefix == mesh.ipv6Prefix;
            message = "Use the application mesh ID and cluster declared by idr.pdns-recursor.clients.${name}.";
          }
        ];
        idr.pdns-recursor-client.${name} = {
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
        message = "Give PowerDNS Recursor ${config.systemd.unitName} a mesh ID distinct from its clients.";
      }
    ];
    idr.secrets-used = map (c: c.psk) clients;
    idr.mesh.peers = lib.mkIf mesh.enable (lib.mkMerge (map (c: {
        ${c.meshId} = {
          inherit (c) psk;
          inbound = {
            dns-tcp = {
              proto = "tcp";
              inherit port;
            };
            dns-udp = {
              proto = "udp";
              inherit port;
            };
          };
        };
      })
      clients));
  };
}
