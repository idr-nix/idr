# The machine's part of its PostgreSQL services: what a service cannot know
# itself, the endpoints and authority of the machine's etcd proxy for its
# mesh cluster, and where the forwarders to etcd dial out.
top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  machine = config;
  physical = import ../preset/network/units.nix {inherit config lib;};
  # The forwarders of every service with a member, nested ones too.
  collect = prefix: name: service: let
    unit = lib.concatStringsSep "-" (lib.filter (part: part != "") [prefix name]);
  in
    lib.optionals (service.idr.postgresql or null != null) (lib.genList (index: "${unit}-etcd-${toString index}") (lib.length (lib.unique service.idr.postgresql.etcd.endpoints)))
    ++ lib.concatLists (lib.mapAttrsToList (collect unit) (service.services or {}));
  forwarders = lib.concatLists (lib.mapAttrsToList (collect "") machine.system.services);

  defaults = {
    config,
    options,
    ...
  }: {
    options.services = mkOption {
      type = types.attrsOf (types.submoduleWith {
        class = "service";
        modules = [defaults];
      });
    };
    config = lib.optionalAttrs (options ? idr.postgresql.etcd.endpoints) {
      idr.postgresql = let
        cluster =
          if config.idr.mesh.etcd != null
          then config.idr.mesh.etcd
          else machine.idr.mesh.defaultEtcd;
        proxy = machine.idr.etcd.proxy.${cluster} or null;
      in {
        etcd = lib.mkIf (proxy != null) {
          endpoints = lib.mkDefault (map (endpoint: {inherit (endpoint) domain port;}) proxy.endpoints);
          caCert = lib.mkDefault proxy.caCert;
        };
      };
    };
  };
in {
  key = toString ./nixos-module.nix;

  options.system.services = mkOption {
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [defaults];
    });
  };

  config.systemd.services = lib.genAttrs forwarders (_: physical.client {});
}
