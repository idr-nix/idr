top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (config.idr) mesh;
  cfg = config.idr.acme-dns;
  api = cfg.settings.api;
  clients = lib.attrValues cfg.clients;
in {
  _class = "service";
  key = toString ./clients.nix;

  options.idr.acme-dns.clients = mkOption {
    default = {};
    description = "Mesh services allowed to call the registration and update API.";
    type = types.attrsOf (types.submodule ({name, ...}: let
      client = cfg.clients.${name};
    in {
      options = {
        meshId = mkOption {
          type = types.strMatching "[0-9a-f]{12}";
          description = "Mesh identity of the issuer.";
        };
        psk = mkOption {
          type = top.idr-lib.types.secret;
          description = "WireGuard preshared key shared with the issuer.";
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = "Service module importing the mesh grant and idr.acme-dns-client.<name>.url.";
        };
      };
      config.module = {config, ...}:
        assert lib.assertMsg mesh.enable "Enable the mesh for acme-dns client ${name}."; {
          _class = "service";
          key = "${toString ./clients.nix}#${mesh.id}#${name}";
          imports = [(lib.modules.importApply ../mesh/service-module.nix top) mesh.peers.${client.meshId}.module];
          options.idr.acme-dns-client.${name}.url = mkOption {
            type = types.str;
            readOnly = true;
            description = "Base URL of the acme-dns API for Lego's ACME_DNS_API_BASE.";
          };
          config = {
            assertions = [
              {
                assertion = config.idr.mesh.enable && config.idr.mesh.id == client.meshId && config.idr.mesh.ipv6Prefix == mesh.ipv6Prefix;
                message = "Use the declared acme-dns client ${name}'s mesh identity and cluster.";
              }
            ];
            idr.acme-dns-client.${name}.url = "${
              if api.tls == "none"
              then "http"
              else "https"
            }://${mesh.id}.mesh:${toString api.port}";
          };
        };
    }));
  };
  config = {
    assertions = [
      {
        assertion = clients == [] || (mesh.enable && lib.elem api.ip ["[::]" ""] && lib.all (client: client.meshId != mesh.id) clients);
        message = "Enable the mesh with an IPv6 API listener and use a distinct identity for acme-dns clients on ${config.systemd.unitName}.";
      }
    ];
    idr.secrets-used = map (client: client.psk) clients;
    idr.mesh.peers = lib.mkIf mesh.enable (lib.mkMerge (map (client: {
        ${client.meshId} = {
          inherit (client) psk;
          inbound.acme-dns-api = {
            proto = "tcp";
            inherit (api) port;
          };
        };
      })
      clients));
  };
}
