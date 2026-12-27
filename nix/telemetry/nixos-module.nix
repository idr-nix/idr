top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.telemetry;
  endpoints = import ./endpoints.nix {inherit lib top;};
  plan = import ./sources.nix {inherit lib top;} config;
  # As nixpkgs names a service's units.
  dash = before: after:
    if after == ""
    then before
    else if before == ""
    then after
    else "${before}-${after}";
  unitName = suffix: types.strMatching "[A-Za-z0-9:_.@\\\\-]+\\.${suffix}";

  beylaDashboard = source: telemetry:
    lib.mkIf telemetry.beyla.enable {
      beyla = lib.mapAttrsRecursive (_: lib.mkDefault) {
        file = builtins.toFile "beyla-dashboard.json" (builtins.toJSON ((lib.importJSON ./dashboards/beyla.json)
          // {
            title = "Beyla requests: ${source}";
          }));
        folder = "Beyla";
        inputs.metrics.signal = "metrics";
        sourceVariable = "source";
      };
    };

  # Hands down to every service, sub-services too, what only the machine
  # knows.
  setter = parent: {
    name,
    config,
    ...
  }: let
    source = dash parent name;
    namespace = plan.namespaceOf "${source}.service";
    otlp = plan.otlpOf source config.idr.telemetry namespace;
    pyroscope = plan.pyroscopeOf source config.idr.telemetry namespace;
  in {
    _class = "service";
    options.services = mkOption {
      type = types.attrsOf (types.submoduleWith {
        class = "service";
        modules = [(setter source)];
      });
    };
    config.idr.telemetry = {
      inherit (plan) collecting;
      networkNamespace = namespace;
      otlp = lib.mkIf (otlp != null) {inherit (otlp) grpc http;};
      pyroscope.address = lib.mkIf (pyroscope != null) pyroscope;
      collector.inventory = lib.mkIf (plan.collector == source) plan.inventory;
      dashboards = beylaDashboard source config.idr.telemetry;
    };
  };

  hostSource = {
    name,
    config,
    ...
  }: let
    declared = endpoints.options {
      unit = {
        type = types.nullOr (unitName "service");
        example = "postgresql.service";
        description = "The unit in whose network namespace the program listens; the root namespace when null.";
      };
    };
    namespace = plan.pushNamespace (plan.programUnits config.units);
    otlp = plan.otlpOf name config namespace;
    endpoint = protocol: over:
      mkOption {
        type = types.nullOr types.str;
        readOnly = true;
        default = otlp.${protocol} or null;
        defaultText = lib.literalMD "set by the machine";
        description = "Where the program sends OTLP over ${over}, as `host:port`: null unless the source declares a signal of format `otlp`.";
      };
  in {
    options =
      declared
      // {
        units = mkOption {
          type = types.listOf (unitName "[a-z]+");
          default = [];
          example = ["postgresql.service" "prometheus-postgres-exporter.service"];
          description = "The source's units by their full names. `<name>@.service` stands for every instance. The journal of each is the source's.";
        };
        otlp =
          declared.otlp
          // {
            grpc = endpoint "grpc" "gRPC";
            http = endpoint "http" "HTTP";
          };
        pyroscope =
          declared.pyroscope
          // {
            address = mkOption {
              type = types.nullOr types.str;
              readOnly = true;
              default = plan.pyroscopeOf name config namespace;
              defaultText = lib.literalMD "set by the machine";
              description = "Where the program sends profiles with a Pyroscope SDK, as `host:port`: null unless the source declares profiles of format `pyroscope`.";
            };
          };
      };
    config.dashboards = beylaDashboard name config;
  };

  # Every unit that some source claims, by the sources that claim it.
  claimants = lib.zipAttrs (lib.concatLists (lib.mapAttrsToList (name: source: map (unit: {${unit} = name;}) (plan.claimsOf name source)) plan.sources));
  claimedTwice = lib.filterAttrs (_: sources: lib.length (lib.unique sources) > 1) claimants;
  # The units whose namespace the legs rely on.
  placed =
    lib.concatLists (lib.mapAttrsToList (name: source:
      map (endpoint: endpoint.unit) (lib.filter (endpoint: endpoint.unit != null) (plan.endpointsOf source))
      ++ lib.optionals (plan.pushes source.telemetry) source.pushUnits)
    plan.sources)
    ++ lib.optional (plan.collector != null) "${plan.collector}.service";
  actual = unit: config.systemd.services.${lib.removeSuffix ".service" unit}.serviceConfig.NetworkNamespacePath or null;
  misplaced = lib.filter (unit: actual unit != plan.namespaceOf unit) (lib.unique placed);
  where = namespace:
    if namespace == null
    then "the root namespace"
    else namespace;
  pushing = lib.filterAttrs (_: source: plan.pushes source.telemetry) plan.sources;
  ambiguous = lib.attrNames (lib.filterAttrs (_: source: lib.length (plan.pushNamespaces source.pushUnits) > 1) pushing);
  # Sources whose programs push to ports 1017 to 1019 of the root namespace.
  rootPushing = lib.attrNames (lib.filterAttrs (_: source: plan.pushNamespace source.pushUnits == null) pushing);
  unprivilegedPortStart = config.boot.kernel.sysctl."net.ipv4.ip_unprivileged_port_start" or null;
  # Sources whose pull legs would bind one port twice.
  crowded = lib.attrNames (lib.filterAttrs (name: source: let
    ports = map (leg: leg.listen) (lib.filter (leg: leg.kind == "pull") (plan.legsOf name source));
  in
    !(lib.allUnique ports))
  plan.sources);
  conflictingTLS = lib.filter (leg: lib.length (lib.unique (map (endpoint: endpoint.tls) leg.requests)) > 1) plan.legs;
  # Private namespaces that the push endpoints of several sources would share.
  crowdedPrivate = lib.filterAttrs (_: sources: lib.length (lib.unique sources) > 1) (lib.zipAttrs (map (leg: {${leg.socketNamespace} = leg.source;}) (lib.filter (leg: leg.kind == "push" && plan.isPrivate leg.socketNamespace) plan.legs)));
  # Addresses of the handoff that the names of sources hash to more than once.
  collided = lib.filterAttrs (_: sources: lib.length sources > 1) plan.addresses;
  # Two followers of one file would put each line in the journal twice.
  followedTwice = lib.filterAttrs (_: logs: lib.length logs > 1) (lib.zipAttrs (map (log: {${log.file} = "logs.${log.name} of ${log.source}";}) plan.logFiles));
  invalidLabels = lib.filter (name: builtins.match "[a-z][a-z0-9_]*" name == null || lib.elem name endpoints.reserved) (lib.attrNames cfg.labels);
  strangeInputs = lib.concatLists (lib.mapAttrsToList (source: dashboards:
    lib.concatLists (lib.mapAttrsToList (dashboard: declared:
      lib.mapAttrsToList (input: _: "${source}.dashboards.${dashboard}.inputs.${input}")
      (lib.filterAttrs (_: input: !(plan.dashboards ? ${input.source})) declared.inputs))
    dashboards))
  plan.dashboards);
  services = lib.attrNames plan.services;
  hosts = lib.attrNames plan.hosts;
  implicitDeclarations = lib.filter (name: let
    source = cfg.sources.${name};
  in
    source.units != [] || source.logs != {} || source.metrics != {} || source.traces != {} || source.profiles != {} || source.beyla.enable)
  (lib.intersectLists plan.implicit (lib.attrNames cfg.sources));
in {
  key = toString ./nixos-module.nix;

  imports = [
    top.self.modules.nixos.private-groups
    (lib.modules.importApply ./legs.nix {
      inherit plan;
      inherit (top.idr-lib) hardening mkSocketProxy;
    })
    (lib.modules.importApply ./files.nix {inherit plan;})
    (lib.modules.importApply ./logs.nix {inherit plan;})
    (lib.modules.importApply ./alerts.nix {inherit plan;})
    (lib.modules.importApply ./dashboards.nix {inherit plan top;})
  ];

  options.system.services = mkOption {
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [(lib.modules.importApply ./service-module.nix top) (setter "")];
    });
  };

  options.idr.telemetry = {
    labels = mkOption {
      type = types.attrsOf types.str;
      default = {};
      example = {environment = "production";};
      description = "Labels that the collector puts on every signal of the machine's sources. A source's own labels replace those of the same name. Names match `[a-z][a-z0-9_]*` and are none of ${lib.concatMapStringsSep ", " (name: "`${name}`") endpoints.reserved}.";
    };

    sources = mkOption {
      type = types.attrsOf (types.submodule hostSource);
      default = {};
      description = ''
        Host sources: units of the machine, outside modular services, that a
        source groups, with what they emit. A modular service is a source of
        its own, under its unit's name, which a host source must not take.

        The implicit sources take only `labels`, `journal.stages`, `alerts`
        and `dashboards` here:
        - `host`: the journal of units that no source claims.
        - `kernel` and `audit`: the kernel's and the audit system's journal.
        - `unattributed`: journal entries without a unit. journald reads the
          sender's unit when it processes an entry, and a short-lived process
          that writes to `/dev/log` or the journal's socket has exited by
          then: any process, a workload's too, can write entries here with an
          identifier and text of its choice, which journald does not
          rate-limit. They also hold real entries of the host, such as some
          of `sudo` and `sshd-session`: send them where `host` goes, and base
          alerts on `audit` or on sources with units, not on their text.
      '';
    };

    helperUnits = mkOption {
      type = types.attrsOf (types.listOf (unitName "[a-z]+"));
      default = {};
      example = {orders = ["orders-cleanup.service"];};
      description = "Units of other modules that work for a source, by the source's name: their journal is the source's. `<name>@.service` stands for every instance.";
    };

    collecting = mkOption {
      type = types.bool;
      readOnly = true;
      default = plan.collecting;
      defaultText = lib.literalMD "whether a modular service has `idr.telemetry.collector.enable`, outside a container";
      description = "Whether a collector runs on the machine. Writers of telemetry run only then.";
    };

    namespaces = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          unit = mkOption {
            type = types.str;
            example = "idr-mesh-netns@orders.service";
            description = "The unit that creates the namespace. Legs start and stop with it, and never keep it.";
          };
          private = mkOption {
            type = types.bool;
            default = false;
            description = "Whether the namespace belongs to one source. A program there pushes OTLP and profiles to `localhost`; in another namespace, any process there can send as the source.";
          };
        };
      });
      default = {};
      description = "For the modules that place units in network namespaces: the namespaces by their paths.";
    };

    unitNamespaces = mkOption {
      type = types.attrsOf types.str;
      default = {};
      example = {"orders.service" = "/run/idr-mesh-netns/orders/namespace";};
      description = "For the modules that place units in network namespaces: the namespace of each unit by its full name, a path in `namespaces`. A unit not listed runs in the root namespace.";
    };
  };

  config.assertions =
    [
      {
        assertion = lib.length plan.collectors <= 1;
        message = "idr.telemetry: a machine has one collector at most, but ${lib.concatStringsSep " and " plan.collectors} set idr.telemetry.collector.enable.";
      }
      {
        assertion = plan.collector == null || plan.isPrivate (plan.namespaceOf "${plan.collector}.service");
        message = "idr.telemetry: the collector ${toString plan.collector} must run in a network namespace of its own, which idr.telemetry.namespaces marks as private: any other process there would reach the declared ports of every source, and could take the addresses that the sources push to.";
      }
      {
        assertion = lib.intersectLists plan.implicit services == [];
        message = "idr.telemetry: ${lib.concatStringsSep ", " plan.implicit} are implicit sources; no modular service may be named so: ${lib.concatStringsSep ", " (lib.intersectLists plan.implicit services)}.";
      }
      {
        assertion = lib.intersectLists hosts services == [];
        message = "idr.telemetry.sources: a host source must not take the name of a modular service: ${lib.concatStringsSep ", " (lib.intersectLists hosts services)}.";
      }
      {
        assertion = lib.all (name: builtins.match "[A-Za-z0-9][A-Za-z0-9_.-]*" name != null) hosts;
        message = "idr.telemetry.sources: host sources are named with letters, digits, _, . and -, beginning with a letter or digit.";
      }
      {
        assertion = implicitDeclarations == [];
        message = "idr.telemetry.sources: the implicit sources take only labels, journal.stages, alerts and dashboards: ${lib.concatStringsSep ", " implicitDeclarations}.";
      }
      {
        assertion = lib.all (name: plan.sources ? ${name}) (lib.attrNames cfg.helperUnits);
        message = "idr.telemetry.helperUnits: no modular service or host source is named ${lib.concatStringsSep ", " (lib.filter (name: !(plan.sources ? ${name})) (lib.attrNames cfg.helperUnits))}.";
      }
      {
        assertion = claimedTwice == {};
        message = "idr.telemetry: a unit belongs to one source at most: ${lib.concatStringsSep "; " (lib.mapAttrsToList (unit: sources: "${unit} is claimed by ${lib.concatStringsSep " and " (lib.unique sources)}") claimedTwice)}.";
      }
      {
        assertion = invalidLabels == [];
        message = "idr.telemetry.labels: names match [a-z][a-z0-9_]* and are none of ${lib.concatStringsSep ", " endpoints.reserved}: ${lib.concatStringsSep ", " invalidLabels}.";
      }
      {
        assertion = lib.all (namespace: cfg.namespaces ? ${namespace}) (lib.attrValues cfg.unitNamespaces);
        message = "idr.telemetry.unitNamespaces: these namespaces have no entry in idr.telemetry.namespaces: ${lib.concatStringsSep ", " (lib.unique (lib.filter (namespace: !(cfg.namespaces ? ${namespace})) (lib.attrValues cfg.unitNamespaces)))}.";
      }
      {
        assertion = misplaced == [];
        message = "idr.telemetry.unitNamespaces must name the network namespace of the collector and of each unit with a telemetry endpoint: ${lib.concatMapStringsSep "; " (unit: "${unit} runs in ${where (actual unit)}, but is listed in ${where (plan.namespaceOf unit)}") misplaced}.";
      }
      {
        assertion = ambiguous == [];
        message = "idr.telemetry.sources: the services of a source that pushes telemetry must share one network namespace: ${lib.concatStringsSep ", " ambiguous}.";
      }
      {
        assertion = rootPushing == [] || unprivilegedPortStart == null || lib.toInt (toString unprivilegedPortStart) >= 1024;
        message = "idr.telemetry: keep net.ipv4.ip_unprivileged_port_start at 1024 or more, so that only privileged processes can bind the ports 1017, 1018 and 1019 that the sources in the root namespace push to: ${lib.concatStringsSep ", " rootPushing}.";
      }
      {
        assertion = conflictingTLS == [];
        message = "idr.telemetry: use the same tcp.tls settings for all scrapes of a listener: ${lib.concatMapStringsSep ", " (leg: "${leg.source} ${leg.destination}") conflictingTLS}.";
      }
      {
        assertion = crowded == [];
        message = "idr.telemetry: the endpoints of a source that the collector reaches in other places, by namespace or address, need distinct ports: ${lib.concatStringsSep ", " crowded}.";
      }
      {
        assertion = crowdedPrivate == {};
        message = "idr.telemetry: a private namespace holds the push endpoints of one source at most: ${lib.concatStringsSep "; " (lib.mapAttrsToList (namespace: sources: "${namespace} holds those of ${lib.concatStringsSep " and " (lib.unique sources)}") crowdedPrivate)}.";
      }
      {
        assertion = collided == {};
        message = "idr.telemetry: the loopback addresses of the handoff come from the names of the sources, and these coincide; rename a source of each: ${lib.concatStringsSep "; " (lib.mapAttrsToList (address: sources: "${address} of ${lib.concatStringsSep " and " (lib.unique sources)}") collided)}.";
      }
      {
        assertion = strangeInputs == [];
        message = "idr.telemetry: the inputs of dashboards name sources that the machine does not have: ${lib.concatStringsSep ", " strangeInputs}.";
      }
      {
        assertion = followedTwice == {};
        message = "idr.telemetry: a log file is declared once: ${lib.concatStringsSep "; " (lib.mapAttrsToList (file: logs: "${file} by ${lib.concatStringsSep " and " logs}") followedTwice)}.";
      }
    ]
    ++ lib.concatLists (lib.mapAttrsToList (name: source:
      endpoints.checks {
        telemetry = source;
        prefix = "idr.telemetry.sources.${name}";
        unitExists = unit: unit == null || config.systemd.services ? ${lib.removeSuffix ".service" unit};
      })
    cfg.sources);
}
