{
  top,
  plan,
  mountPlan,
  exe,
  storage,
}: {
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  options = {
    check = mkOption {
      type = types.listOf (types.coercedTo types.path (path: "${path}") types.str);
      default = [];
      description = ''
        Command and arguments to verify that work has drained and admission
        is closed through the switch. Runs as root on the host against the
        outgoing active service. A nonzero exit status blocks the switch.
      '';
    };
    timeoutSeconds = mkOption {
      type = types.ints.positive;
      default = 30;
      description = "Seconds the outgoing unit's drain check may run before it blocks the switch.";
    };
    triggers = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "Additional values whose changes require the service to drain, such as the path of a control socket.";
    };
  };
  defaults = lib.mapAttrs (_: option: option.default) options;
  serviceModule = {
    _class = "service";
    options.services = services;
    options.idr.drain =
      options
      // {
        units = mkOption {
          type = types.attrsOf (types.submodule {inherit options;});
          default = {};
          description = "Drain checks and triggers for helper services, by relative name.";
        };
      };
  };
  services = mkOption {
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [serviceModule];
    });
  };
  # JoinsNamespaceOf can inherit a different network even if the names
  # of all peers stay the same. Peer references can form cycles.
  network = unit: let
    placement = key: let
      peer = config.systemd.services.${lib.removeSuffix ".service" key} or {};
      path = peer.serviceConfig.NetworkNamespacePath or null;
    in {
      inherit key path;
      enabled = peer.enable or false;
      # An explicit path takes precedence over PrivateNetwork. Toggling
      # the flag alone then leaves surviving processes in the same network.
      private =
        if lib.isString path && lib.hasPrefix "/" path
        then false
        else peer.serviceConfig.PrivateNetwork or false;
      joins = lib.filter (s: s != "") (lib.concatMap (lib.splitString " ") (lib.toList (peer.unitConfig.JoinsNamespaceOf or [])));
    };
  in
    builtins.genericClosure {
      startSet = [(placement "${unit}.service")];
      operator = peer: map placement peer.joins;
    };
  entries = top.idr-lib.concatMapServices (name: service: let
    drain = service.idr.drain;
    helpers = lib.attrNames service.systemd.services;
  in
    map (helper: let
      unit = top.idr-lib.serviceUnitName name helper;
      cfg =
        if helper == ""
        then drain
        else drain.units.${helper} or defaults;
      definition = config.systemd.services.${unit} or {serviceConfig = {};};
      settings = definition.serviceConfig;
      processes =
        {
          process = "Workers";
          none = "All";
        }.${
          settings.KillMode or "control-group"
        } or "Managed";
      delegated = !lib.elem (settings.Delegate or false) [false "no" "false" "0" ""];
      devices = config.idr.pci.drainTriggers.${unit} or [];
      guarded = cfg.check != [] || cfg.triggers != [] || (processes != "Managed" && (delegated || devices != []));
      mounts = plan."${unit}.service" or {};
      directories = lib.filter (entry: storage.keeps entry definition) (storage.byUnit.${unit} or []);
      paths =
        map (m: m.source) (lib.attrValues mounts)
        ++ map (d: storage.dataSource d.dataDir) directories
        ++ lib.concatMap (dir: [dir.host dir.public]) (storage.stateDirectories definition)
        ++ storage.runtimeDirectories definition;
      identity =
        lib.optionalAttrs (devices != []) {inherit devices;}
        // lib.optionalAttrs (settings ? Slice) {inherit (settings) Slice;}
        // {
          inherit (cfg) triggers;
          inherit processes;
          checked = cfg.check != [];
          network = network unit;
          state = settings.StateDirectory or [];
          runtime = settings.RuntimeDirectory or [];
          data =
            map (d: {
              inherit (d) dataDir stateDirectory;
              inherit (d.deps) units mounts;
            })
            directories;
          filesystems = lib.filterAttrs (path: _: lib.any (storage.within path) paths) storage.backing;
          views = lib.mapAttrs (_: m: removeAttrs m ["working" "onChange"]) mounts;
        };
    in {
      inherit unit processes;
      exists = lib.elem helper helpers;
      inherit (cfg) check timeoutSeconds;
      enable = guarded && (definition.enable or true);
      fingerprint = builtins.hashString "sha256" (builtins.toJSON identity);
    }) (lib.unique (helpers ++ lib.attrNames drain.units)))
  config.system.services;
  guards = lib.listToAttrs (map (entry:
    lib.nameValuePair "${entry.unit}.service" {
      inherit (entry) fingerprint processes;
      # Use a separate process for the deadline. The single-threaded
      # mount helper can block its RTS while waiting for a command.
      check = lib.optionals (entry.check != []) (["${pkgs.coreutils}/bin/timeout" "--kill-after=1s" "${toString entry.timeoutSeconds}s"] ++ entry.check);
    })
  (lib.filter (entry: entry.enable) entries));
  inventory = pkgs.writeText "idr-service-drain.json" (builtins.toJSON {
    version = 1;
    state = guards;
  });
in {
  options.system.services = services;
  config = {
    assertions = map (entry: {
      assertion =
        entry.exists
        && !lib.hasSuffix "@" entry.unit
        && (
          if entry.check == []
          then entry.processes != "Managed"
          else lib.hasPrefix "/" (lib.head entry.check)
        );
      message = "idr.drain: use a concrete service and an absolute check executable for ${entry.unit}. Triggers alone require KillMode=process or none.";
    }) (lib.filter (entry: entry.enable) entries);
    environment.etc."idr-service-drain.json".source = inventory;
    system.preSwitchChecks.idr-service-drain = ''
      if [ "$2" != boot ] && [ -f /run/current-system/etc/idr-service-drain.json ]; then
        ${exe} drain /run/current-system/etc/idr-service-drain.json ${inventory} ${mountPlan}
      fi
    '';
  };
}
