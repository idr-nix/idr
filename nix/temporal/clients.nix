top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.temporal;
  mesh = config.idr.mesh;
  unit = config.systemd.unitName;
  clients = lib.attrValues cfg.clients;
  peers = lib.filter (c: c.meshId != null && c.psk != null) clients;
in {
  _class = "service";
  key = toString ./clients.nix;
  imports = [(lib.modules.importApply ./client-options.nix top)];

  options.idr.temporal.clients = mkOption {
    default = {};
    description = "Applications and workers with access to the Temporal frontend's gRPC port.";
    type = types.attrsOf (types.submodule ({name, ...}: {
      options = {
        meshId = mkOption {
          type = types.nullOr (types.strMatching "[0-9a-f]{12}");
          default = null;
          description = "Application mesh ID. Omit it and psk for a client in the server's network namespace.";
        };
        psk = mkOption {
          type = types.nullOr top.idr-lib.types.secret;
          default = null;
          description = "WireGuard preshared key shared with the application.";
        };
        namespace = mkOption {
          type = types.nonEmptyStr;
          default = "default";
          description = "Suggested Temporal namespace for the application. This does not create a namespace or grant permissions.";
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = "Module for the application that provides idr.temporal-client.<name> and the mesh peer when configured.";
        };
      };
      config.module = lib.modules.importApply ./client.nix {
        inherit name top;
        inherit (cfg.clients.${name}) meshId namespace;
        server = {
          inherit unit;
          inherit (mesh) id;
          inherit (config.idr.network) namespace;
          inherit (cfg) port;
          peer = mesh.peers.${cfg.clients.${name}.meshId}.module or (throw "Enable the mesh on ${unit} and set idr.temporal.clients.${name}.psk for this mesh client.");
        };
      };
    }));
  };

  config = {
    assertions = [
      {
        assertion = clients == [] || lib.elem "frontend" cfg.services;
        message = "Enable the Temporal frontend on ${unit} to declare clients.";
      }
      {
        assertion = lib.all (c: (c.meshId == null) == (c.psk == null)) clients;
        message = "Set meshId and psk together for each mesh client of Temporal service ${unit}.";
      }
      {
        assertion = peers == [] || (mesh.enable && lib.all (c: c.meshId != mesh.id) peers);
        message = "Temporal service ${unit} needs an enabled mesh ID distinct from its mesh clients.";
      }
    ];
    idr.secrets-used = map (c: c.psk) peers;
    idr.mesh.peers = lib.mkIf mesh.enable (lib.mkMerge (map (c: {
        ${c.meshId} = {
          inherit (c) psk;
          inbound.temporal = {
            proto = "tcp";
            inherit (cfg) port;
          };
        };
      })
      peers));
  };
}
