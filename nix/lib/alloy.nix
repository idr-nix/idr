{
  lib,
  isSecret,
}: let
  is = kind: value: lib.isAttrs value && value._alloy or null == kind;
  secretLabel = secret: "secret_${builtins.substring 0 16 (builtins.hashString "sha256" (toString secret.path))}";
  found = value:
    if isSecret value
    then [value]
    else if is "expr" value
    then []
    else if lib.isAttrs value
    then lib.concatMap found (lib.attrValues value)
    else if lib.isList value
    then lib.concatMap found value
    else [];
  present = lib.filterAttrs (_: value: value != null);
  literal = value:
    if is "expr" value
    then value.code
    else if isSecret value
    then "local.file.${secretLabel value}.content"
    else if lib.isAttrs value
    then "{${lib.concatStringsSep ", " (lib.mapAttrsToList (name: inner: "${builtins.toJSON name} = ${literal inner}") (present value))}}"
    else if lib.isList value
    then "[${lib.concatMapStringsSep ", " literal value}]"
    else builtins.toJSON value;
  statement = indent: name: value:
    if value == null
    then ""
    else if is "block" value
    then "${indent}${name}${lib.optionalString (value.label != null) " ${builtins.toJSON value.label}"} {\n${body "${indent}  " value.body}${indent}}\n"
    else if lib.isList value && value != [] && lib.all (is "block") value
    then lib.concatMapStrings (statement indent name) value
    else "${indent}${name} = ${literal value}\n";
  # A body is an attribute set, or a list of them where the order of its blocks matters.
  body = indent: content: lib.concatMapStrings (part: lib.concatStrings (lib.mapAttrsToList (statement indent) part)) (lib.toList content);
in rec {
  componentIdentifier = lib.stringAsChars (character:
    if builtins.match "[A-Za-z0-9_]" character != null
    then character
    else "_");

  expr = code: {
    _alloy = "expr";
    inherit code;
  };

  block = body: {
    _alloy = "block";
    label = null;
    inherit body;
  };

  labeled = label: body: {
    _alloy = "block";
    inherit label body;
  };

  secrets = settings: lib.unique (found settings);

  render = {
    blocks ? {},
    components ? {},
  }: let
    files = lib.listToAttrs (map (secret:
      lib.nameValuePair (secretLabel secret) {
        filename = toString secret.path;
        is_secret = true;
      }) (secrets {inherit blocks components;}));
    all = lib.recursiveUpdate components (lib.optionalAttrs (files != {}) {"local.file" = files;});
  in
    body "" [
      (lib.mapAttrs (_: block) blocks)
      (lib.mapAttrs (_: lib.mapAttrsToList labeled) all)
    ];

  sinkModules = {
    service,
    sink,
    id ? null,
  }: configurations: let
    modules = lib.concatMap (machine: let
      services = machine.config.system.services;
      sinks = services.${service}.idr.alloy.sinks or {};
    in
      lib.optional (services ? ${service} && sinks ? ${sink} && (id == null || sinks.${sink}.id == id)) sinks.${sink}.module)
    (lib.attrValues configurations);
  in
    if modules == []
    then throw "idr-lib.alloy.sinkModules: no machine has the service ${service} with idr.alloy.sinks.${sink}."
    else modules;

  dashboards = {
    service,
    datasources,
    folder ? null,
    exclude ? [],
  }: configurations: let
    # The signals of each kind of sink.
    takes = {
      loki = ["logs"];
      mimir = ["metrics"];
      tempo = ["traces"];
      pyroscope = ["profiles"];
      otlp = ["logs" "metrics" "traces"];
    };
    collectors = lib.filter (machine: machine.config.system.services ? ${service}) (lib.attrValues configurations);
    mapping = lib.mapAttrs (uid: value:
      if lib.isString value || lib.isList value
      then {
        sinks = lib.toList value;
        signal = null;
        match = {};
      }
      else {
        sinks = lib.toList value.sinks;
        signal = value.signal or null;
        match = value.match or {};
      })
    datasources;
    sinksOf = machine: machine.config.system.services.${service}.idr.alloy.sinks;
    destination = sink: {
      inherit (sink) kind;
      id = sink.id or null;
      cluster = sink.cluster or null;
      url = sink.url or null;
      tenant = sink.tenant or null;
      queueIdentity = sink.queueIdentity or null;
    };
    matches = entry: sink: lib.intersectAttrs entry.match (destination sink) == entry.match;
    # A sink's local name need not denote the same destination on another collector.
    destinations = entry: name:
      lib.unique (lib.concatMap (machine: let
        sinks = sinksOf machine;
      in
        lib.optional (sinks ? ${name} && matches entry sinks.${name}) (destination sinks.${name}))
      collectors);
    problems = lib.concatLists (lib.mapAttrsToList (uid: entry:
      lib.concatMap (name: let
        found = destinations entry name;
      in
        if found == []
        then ["${uid}: no collector has a sink ${name} matching ${builtins.toJSON entry.match}"]
        else lib.optional (lib.length found > 1) "${uid}: sink ${name} has several destinations ${builtins.toJSON found}; select one with match")
      entry.sinks)
    mapping);
    # Which data source receives which signal of which source.
    received = lib.concatMap (machine:
      lib.concatLists (lib.mapAttrsToList (uid: entry:
        lib.concatMap (name: let
          sinks = sinksOf machine;
          sink = sinks.${name};
          signals =
            if entry.signal != null
            then [entry.signal]
            else if lib.length takes.${sink.kind} == 1
            then takes.${sink.kind}
            else throw "idr-lib.alloy.dashboards: the sink ${name} takes ${lib.concatStringsSep ", " takes.${sink.kind}}: give the data source ${uid} as {sinks = [\"${name}\"]; signal = ...;}.";
        in
          lib.optionals (sinks ? ${name} && matches entry sink) (lib.concatLists (lib.mapAttrsToList (source: signalsHere:
            map (signal: {inherit source signal uid;}) (lib.intersectLists signals signalsHere))
          sink.received)))
        entry.sinks)
      mapping))
    collectors;
    # The data sources that receive each signal of each source, as
    # {<source> = {<signal> = [<uid>];};}.
    reach = lib.mapAttrs (_: entries: lib.mapAttrs (_: map (entry: entry.uid)) (lib.groupBy (entry: entry.signal) entries)) (lib.groupBy (entry: entry.source) received);
    # Each source's dashboards from every machine, which must agree.
    declared = lib.zipAttrs (lib.concatMap (machine: let
      inventory = machine.config.system.services.${service}.idr.telemetry.collector.inventory;
    in
      lib.optionals (inventory != null) (lib.concatLists (lib.mapAttrsToList (source: declaration:
        lib.mapAttrsToList (name: dashboard: {
          "${source}/${name}" = {
            inherit source name dashboard;
            machine = machine.config.networking.hostName;
          };
        })
        declaration.dashboards)
      inventory.sources)))
    collectors);
    agreed = lib.mapAttrs (key: copies: let
      first = lib.head copies;
      other = lib.findFirst (copy: copy.dashboard != first.dashboard) null copies;
    in
      if other == null
      then first
      else throw "idr-lib.alloy.dashboards: the dashboard ${first.name} of the source ${first.source} differs between ${first.machine} and ${other.machine}: declare it alike on every machine.")
    (removeAttrs declared exclude);
    uidOf = text:
      if builtins.match "[A-Za-z0-9_-]{1,40}" text != null
      then text
      else "${builtins.substring 0 31 (lib.replaceStrings ["."] ["_"] text)}-${builtins.substring 0 8 (builtins.hashString "sha256" text)}";
    folderOf = title: "idr-${builtins.substring 0 12 (builtins.hashString "sha256" "${toString folder}/${title}")}";
    bind = entry:
      lib.mapAttrs (_: input: {
        datasources = lib.sort lib.lessThan (lib.unique (reach.${input.source}.${input.signal} or []));
        inherit (input) optional label;
      })
      entry.dashboard.inputs;
    bound = lib.filterAttrs (_: entry: lib.any (input: input.datasources != []) (lib.attrValues (bind entry))) agreed;
    dashboardUid = entry: uidOf "${entry.source}-${entry.name}";
    collisions = lib.filterAttrs (_: entries: lib.length entries > 1) (lib.groupBy dashboardUid (lib.attrValues bound));
    titles = lib.unique (lib.filter (title: title != null) (map (entry: entry.dashboard.folder) (lib.attrValues bound)));
    folderAttrs = lib.optionalAttrs (folder != null) {parent = folder;};
  in
    if problems != []
    then throw "idr-lib.alloy.dashboards: ${lib.concatStringsSep "; " problems}."
    else if collisions != {}
    then throw "idr-lib.alloy.dashboards: dashboards share a UID: ${lib.concatStringsSep "; " (lib.mapAttrsToList (uid: entries: "${uid} from ${lib.concatMapStringsSep ", " (entry: "${entry.source}/${entry.name}") entries}") collisions)}."
    else {
      dashboards = lib.mapAttrs' (_: entry:
        lib.nameValuePair (dashboardUid entry) ({
            inherit (entry.dashboard) file;
            inputs = bind entry;
            sourcePath = "telemetry/${entry.source}/${entry.name}";
            constants = lib.optionalAttrs (entry.dashboard.sourceVariable != null) {${entry.dashboard.sourceVariable} = entry.source;};
          }
          // (
            if entry.dashboard.folder != null
            then {folder = folderOf entry.dashboard.folder;}
            else lib.optionalAttrs (folder != null) {inherit folder;}
          )))
      bound;
      folders = lib.listToAttrs (map (title: lib.nameValuePair (folderOf title) ({inherit title;} // folderAttrs)) titles);
    };
}
