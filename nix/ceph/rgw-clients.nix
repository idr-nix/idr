{
  top,
  tls,
}: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  common = import ./options.nix {inherit lib;};
  cfg = config.idr.ceph-rgw;
  mesh = config.idr.mesh;
  clients = lib.attrValues cfg.clients;
  keyFor = config.idr.ceph-client.${cfg.client}.rgwKey;
  missing = name: "idr.ceph-rgw.clients.${name} needs a declared bucket and an access key of a declared user in the bucket owner's tenant.";
in {
  _class = "service";
  key = toString ./rgw-clients.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "RADOS Gateway accepts one secret per S3 access key ID. Deploy a second key before switching clients." (map keyFor clients))
  ];
  options.idr.ceph-rgw.clients = mkOption {
    default = {};
    description = "Applications that use S3 through this gateway. Each receives one key of a declared user, with that user's existing permissions.";
    type = types.attrsOf (types.submodule ({name, ...}: let
      client = cfg.clients.${name};
      source = keyFor client;
    in {
      options = {
        meshId = mkOption {
          type = common.meshId;
          description = "The application's mesh ID.";
        };
        psk = mkOption {
          type = top.idr-lib.types.secret;
          description = "WireGuard preshared key shared with the application.";
        };
        bucket = mkOption {
          type = types.nonEmptyStr;
          description = "The bucket in cluster.rgw.buckets for the application to use.";
        };
        user = mkOption {
          type = types.nonEmptyStr;
          description = "The user ID in cluster.rgw.users.";
        };
        accessKey = mkOption {
          type = types.nonEmptyStr;
          description = "The access key ID in the user's keys.";
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = "Module for the application, providing its mesh peer and idr.ceph-rgw-client.<name>.";
        };
      };
      config.module = {config, ...}: let
        app = config.idr.ceph-rgw-client.${name};
      in {
        _class = "service";
        key = "${toString ./rgw-clients.nix}#${mesh.id}#${name}";
        imports = [
          (lib.modules.importApply ./client-options.nix top)
          mesh.peers.${client.meshId}.module
        ];
        assertions = [
          {
            assertion = config.idr.mesh.enable && config.idr.mesh.id == client.meshId && config.idr.mesh.ipv6Prefix == mesh.ipv6Prefix;
            message = "Use the application mesh ID and cluster declared by idr.ceph-rgw.clients.${name}.";
          }
        ];
        idr.ceph-rgw-client.${name} = {
          host = "${mesh.id}.mesh";
          inherit (cfg) port;
          inherit tls;
          inherit (client) bucket accessKey;
          secretKey = assert lib.assertMsg (source != null) (missing name); source;
        };
        idr.mesh.dependencies = [mesh.id];
        idr.secrets-used = [app.secretKey];
        idr.secrets-restarts = lib.mkIf (app.onChange == "restart") [app.secretKey.restartTarget];
        idr.secrets-reloads = lib.mkIf (app.onChange == "reload") [app.secretKey.reloadTarget];
        systemd.service.serviceConfig.SupplementaryGroups = [app.secretKey.group];
      };
    }));
  };

  config = {
    assertions =
      lib.mapAttrsToList (name: client: {
        assertion = keyFor client != null;
        message = missing name;
      })
      cfg.clients
      ++ [
        {
          assertion = clients == [] || (mesh.enable && lib.all (c: c.meshId != mesh.id) clients);
          message = "Give the RADOS gateway a mesh ID distinct from its S3 clients.";
        }
      ];
    idr.secrets-used = map (client: client.psk) clients;
    idr.mesh.peers = lib.mkMerge (map (client: {
        ${client.meshId} = {
          inherit (client) psk;
          inbound.rgw = {
            proto = "tcp";
            inherit (cfg) port;
          };
        };
      })
      clients);
  };
}
