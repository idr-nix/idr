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
      idr.secrets-rotation-blocked = lib.mkOption {
        type = lib.types.listOf lib.types.raw;
        default = [];
        internal = true;
        description = "Credentials whose consumers require a coordinated migration.";
      };
      idr.secrets-recipients = lib.mkOption {
        description = "As the machine's idr.secrets-recipients.";
        type = lib.types.listOf lib.types.raw;
        default = [];
      };
      idr.secrets-issuer-retention = lib.mkOption {
        description = "As the machine's idr.secrets-issuer-retention.";
        type = lib.types.listOf lib.types.raw;
        default = [];
        internal = true;
      };
      idr.secrets-certificates = lib.mkOption {
        description = "As the machine's idr.secrets-certificates, which the service's name precedes.";
        type = lib.types.attrsOf lib.types.str;
        default = {};
        internal = true;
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
      idr.secrets-restarts = lib.mkOption {
        description = ''
          Restart targets of the secrets that this service restarts for, as
          in the machine's idr.secrets-restarts: a deployment that changes
          what one of them is made from restarts the service itself, as it
          does for a change of the unit, and waits for it. The service is
          ordered after the targets through a target of its own.
        '';
        type = lib.types.listOf lib.types.str;
        default = [];
      };
      idr.secrets-restarts-units = lib.mkOption {
        description = ''
          Restart targets of the secrets that the service's other units
          restart for, by the units' names under `systemd.services`. The
          units order themselves.
        '';
        type = lib.types.attrsOf (lib.types.listOf lib.types.str);
        default = {};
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
  blocked = service: service.idr.secrets-rotation-blocked ++ lib.concatMap blocked (lib.attrValues service.services);
  recipients = service: service.idr.secrets-recipients ++ lib.concatMap recipients (lib.attrValues service.services);
  issuers = service: service.idr.secrets-issuer-retention ++ lib.concatMap issuers (lib.attrValues service.services);
  certificates = parent: name: service: let
    full = serviceName parent name;
  in
    lib.mapAttrs' (certificate: lib.nameValuePair "${full}-${certificate}") service.idr.secrets-certificates
    // lib.concatMapAttrs (certificates full) service.services;
  # Each service's unit is named as its secrets are.
  subscribers = parent: name: service: let
    full = serviceName parent name;
    reloads = service.idr.secrets-reloads;
    restarts = service.idr.secrets-restarts;
  in
    lib.optional (reloads != null || restarts != []) {
      service = full;
      target = "idr-secrets-for-${full}";
      reloads = lib.optionals (reloads != null) reloads;
      inherit restarts;
    }
    ++ lib.concatLists (lib.mapAttrsToList (subscribers full) service.services);
  # The restart targets of a service's other units, under the units' names.
  units = parent: name: service: let
    full = serviceName parent name;
  in
    lib.concatLists (lib.mapAttrsToList (unit: targets:
      map (target: {
        service = serviceName full unit;
        inherit target;
      })
      targets)
    service.idr.secrets-restarts-units)
    ++ lib.concatLists (lib.mapAttrsToList (units full) service.services);
  subscribed = lib.concatLists (lib.mapAttrsToList (subscribers "") machine.system.services);
  # Those that restart for secrets and that a deployment would only reload.
  reloaded = map (sub: sub.service) (lib.filter (sub: sub.restarts != [] && machine.systemd.services.${sub.service}.reloadIfChanged) subscribed);
  entries = targets:
    lib.concatMap (sub:
      map (target: {
        inherit (sub) service;
        inherit target;
      }) (targets sub))
    subscribed;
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
    idr.secrets-rotation-blocked = lib.concatMap blocked (lib.attrValues machine.system.services);
    idr.secrets-recipients = lib.concatMap recipients (lib.attrValues machine.system.services);
    idr.secrets-issuer-retention = lib.concatMap issuers (lib.attrValues machine.system.services);
    idr.secrets-certificates = lib.concatMapAttrs (certificates "") machine.system.services;
    idr.secrets-reloads = entries (sub: sub.reloads);
    idr.secrets-restarts = entries (sub: sub.restarts) ++ lib.concatLists (lib.mapAttrsToList (units "") machine.system.services);
    # Changing which secrets Envoy reads changes this target's dependencies,
    # not the running consumer's unit. Wants keeps removal from stopping it.
    systemd.targets = lib.listToAttrs (map (sub: let
      follows = sub.reloads ++ sub.restarts;
    in
      lib.nameValuePair sub.target {
        description = "Secrets for ${sub.service}.service";
        wants = follows;
        after = follows;
        unitConfig.ReloadPropagatedFrom = sub.reloads;
      })
    subscribed);
    # The service is ordered after its secrets only through its own target,
    # which never restarts. While a unit that it is ordered after restarts,
    # systemd starts no such unit before all of them have stopped, and
    # instances that restart by turns never all stop.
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
      {
        assertion = reloaded == [];
        message = "idr.secrets-restarts: a deployment reloads a unit with reloadIfChanged where it would restart it, so a changed secret would not reach ${lib.concatStringsSep ", " reloaded}.";
      }
    ];
  };
}
