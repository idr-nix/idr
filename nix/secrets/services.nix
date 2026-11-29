# Modular services declare secrets like the machine does: a service's
# idr.secrets-source.<name> becomes the machine's svc-<service>--<name>, and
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
      idr.secrets-source = lib.mkOption {
        description = ''
          Secrets this service uses, each a secret reference or a secret source
          as in the machine's idr.secrets-source. The machine provides each as
          `svc-<service>--<name>`, where `<service>` is this service's name, joined
          with its parents' by `-` for nested services.
        '';
        type = lib.types.lazyAttrsOf top.idr-lib.types.localSecretOrSource;
        default = {};
      };
      idr.secrets = lib.mkOption {
        description = "Resolved secrets of this service's idr.secrets-source, providing paths and access control metadata.";
        type = lib.types.lazyAttrsOf top.idr-lib.types.secret;
        readOnly = true;
      };
      idr.secrets-recipients = lib.mkOption {
        description = "As the machine's idr.secrets-recipients.";
        internal = true;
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
        internal = true;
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
    config.idr.secrets = lib.mapAttrs (secret: _: machine.idr.secrets.${machineName full secret}) config.idr.secrets-source;
  };

  # Every service's secrets under their machine names, nested services included.
  collect = parent: name: service: let
    full = serviceName parent name;
  in
    lib.mapAttrsToList (secret: lib.nameValuePair (machineName full secret)) service.idr.secrets-source
    ++ lib.concatLists (lib.mapAttrsToList (collect full) service.services);
  declared = lib.concatLists (lib.mapAttrsToList (collect "") machine.system.services);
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
    idr.secrets-source = lib.listToAttrs declared;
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
