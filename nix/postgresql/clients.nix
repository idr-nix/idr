# The services that use the cluster. Each connects as a role of its name to
# its database and those that the role owns, which the cluster admits from
# the service's mesh addresses alone, without a password.
top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  outer = config;
  cfg = config.idr.postgresql;
  id = config.idr.mesh.id;
  prefix = config.idr.mesh.ipv6Prefix;
  # pg_hba.conf's quoting, which keeps a name from being a keyword.
  quoted = name: "\"${lib.replaceStrings ["\""] ["\"\""] name}\"";
in {
  options.idr.postgresql.clients = mkOption {
    type = types.attrsOf (types.submodule ({
      name,
      config,
      ...
    }: {
      options = {
        meshId = mkOption {
          type = types.strMatching "[0-9a-f]{12}";
          example = "a1a1a1a1a1a1";
          description = "The mesh ID of the service that connects as the role `<name>`.";
        };
        psk = mkOption {
          type = top.idr-lib.types.secret;
          description = "Mesh PSK between the cluster and that service, whose machines provide it too. Clients with one `meshId` give the same PSK.";
        };
        database = mkOption {
          type = types.str;
          default = name;
          defaultText = lib.literalMD "the client's name";
          description = "The database that the client connects to. It is declared in `databases`, owned by the role of its name if there is one, else by the client. The client also connects to every other database that its role owns.";
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = ''
            Module for the client's service to import, with the mesh service
            module: it peers the service with the cluster, runs Envoy to the
            primary in its workload, and gives it the connection's settings in
            `idr.postgresql-client.<name>` and libpq's environment. The PSK
            must then be a secret source.
          '';
        };
      };
      config.module = lib.modules.importApply ./client.nix {
        inherit top name;
        client = config;
        service = {
          inherit id prefix;
          inherit (cfg) port;
          peer = outer.idr.mesh.peers.${config.meshId}.module;
        };
      };
    }));
    default = {};
    description = ''
      Services that use the cluster, each by its mesh ID. A client removed
      from the configuration loses its login; its role and database stay.
    '';
  };

  config = lib.mkIf config.idr.mesh.enable {
    assertions = [
      {
        assertion = lib.all (client: client.meshId != id) (lib.attrValues cfg.clients);
        message = "idr.postgresql.clients of service ${config.systemd.unitName}: a client is another service than the cluster.";
      }
    ];

    idr.mesh.peers = lib.mkMerge (lib.mapAttrsToList (_: client: {
        ${client.meshId} = {
          inherit (client) psk;
          # PostgreSQL, and Patroni's API, which tells the client's Envoy
          # the primary.
          inbound = {
            postgresql = {
              proto = "tcp";
              inherit (cfg) port;
            };
            patroni = {
              proto = "tcp";
              port = import ./api-port.nix;
            };
          };
        };
      })
      cfg.clients);
    idr.postgresql = {
      roles = lib.mapAttrs (_: _: {}) cfg.clients;
      databases = lib.mkMerge (lib.mapAttrsToList (name: client: {
          ${client.database}.owner = lib.mkIf (!(cfg.roles ? ${client.database})) (lib.mkDefault name);
        })
        cfg.clients);
      patroni.settings.postgresql.pg_hba = lib.mkBefore (lib.mapAttrsToList (name: client: let
          owned = lib.attrNames (lib.filterAttrs (_: database: database.owner == name) cfg.databases);
        in "host ${lib.concatMapStringsSep "," quoted (lib.unique ([client.database] ++ owned))} ${quoted name} ${top.idr-lib.meshRange {
          ipv6Prefix = prefix;
          id = client.meshId;
        }} trust")
        cfg.clients);
    };
  };
}
