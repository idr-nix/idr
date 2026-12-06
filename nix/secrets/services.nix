# Modular services declare secrets like the machine does: a service's
# idr.secrets.<name> becomes the machine's svc-<service>--<name>, and
# the service reads the result from its own idr.secrets.<name>.
top: {
  config,
  lib,
  ...
}: let
  machine = config;
  # Names of nested services, joined as nixpkgs joins their unit names.
  serviceName = parent: name:
    if parent == ""
    then name
    else if name == ""
    then parent
    else "${parent}-${name}";
  machineName = service: secret: "svc-${service}--${secret}";

  serviceModule = parent: {
    name,
    config,
    ...
  }: let
    full = serviceName parent name;
  in {
    _class = "service";
    options = {
      idr.secrets = lib.mkOption {
        description = ''
          Secrets of this service by name, declared and read as the machine's
          idr.secrets. The machine provides each as `svc-<service>--<name>`,
          where `<service>` is this service's name, joined with its parents' by
          `-` for nested services.
        '';
        type = lib.types.lazyAttrsOf (top.idr-lib.types.secretNamed (machineName full));
        default = {};
      };
      idr.secrets-used = lib.mkOption {
        description = "Secrets that this service's modules use, as the machine's idr.secrets-used.";
        type = lib.types.listOf lib.types.raw;
        default = [];
      };
      idr.secrets-recipients = lib.mkOption {
        description = "As the machine's idr.secrets-recipients.";
        type = lib.types.listOf lib.types.raw;
        default = [];
      };
      idr.secrets-reloads = lib.mkOption {
        description = ''
          Secret reload targets to follow through a single per-service target.
          A deployment also reloads the service itself and waits for it, as in
          the machine's idr.secrets-reloads. An empty list keeps the target in
          place when a service adds or removes its last secret.
        '';
        type = lib.types.nullOr (lib.types.listOf lib.types.str);
        default = null;
      };
      services = lib.mkOption {
        type = lib.types.attrsOf (lib.types.submoduleWith {
          class = "service";
          modules = [(serviceModule full)];
        });
      };
    };
  };

  # Every service's secrets under their machine names, nested services included.
  collect = parent: name: service: let
    full = serviceName parent name;
  in
    lib.mapAttrsToList (secret: lib.nameValuePair (machineName full secret)) service.idr.secrets
    ++ lib.concatLists (lib.mapAttrsToList (collect full) service.services);
  declared = lib.concatLists (lib.mapAttrsToList (collect "") machine.system.services);
  used = service: service.idr.secrets-used ++ lib.concatMap used (lib.attrValues service.services);
  recipients = service: service.idr.secrets-recipients ++ lib.concatMap recipients (lib.attrValues service.services);
  # Each service's unit is named as its secrets are.
  subscribers = parent: name: service: let
    full = serviceName parent name;
  in
    lib.optional (service.idr.secrets-reloads != null) {
      service = full;
      target = "idr-secrets-for-${full}";
      sources = service.idr.secrets-reloads;
    }
    ++ lib.concatLists (lib.mapAttrsToList (subscribers full) service.services);
  subscribed = lib.concatLists (lib.mapAttrsToList (subscribers "") machine.system.services);
in {
  key = toString ./services.nix;

  options.system.services = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submoduleWith {
      class = "service";
      modules = [(serviceModule "")];
    });
  };

  config = {
    idr.secrets = lib.listToAttrs declared;
    idr.secrets-used = lib.concatMap used (lib.attrValues machine.system.services);
    idr.secrets-recipients = lib.concatMap recipients (lib.attrValues machine.system.services);
    idr.secrets-reloads = lib.concatMap (sub:
      map (target: {
        inherit (sub) service;
        inherit target;
      })
      sub.sources)
    subscribed;
    # Changing which secrets Envoy reads changes this target's dependencies,
    # not the running consumer's unit. Wants keeps removal from stopping it.
    systemd.targets = lib.listToAttrs (map (sub:
      lib.nameValuePair sub.target {
        description = "Secrets for ${sub.service}.service";
        wants = sub.sources;
        after = sub.sources;
        unitConfig.ReloadPropagatedFrom = sub.sources;
      })
    subscribed);
    systemd.services = lib.listToAttrs (map (sub:
      lib.nameValuePair sub.service {
        wants = ["${sub.target}.target"];
        after = ["${sub.target}.target"];
        unitConfig.ReloadPropagatedFrom = ["${sub.target}.target"];
      })
    subscribed);
    assertions = [
      {
        assertion = lib.allUnique (map (entry: entry.name) declared);
        message = "Modular service secrets are provided as svc-<service>--<name>, which must be unique.";
      }
    ];
  };
}
