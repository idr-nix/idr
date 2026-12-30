# Names, paths and helpers that the parts of the service module share.
{
  top,
  lib,
  config,
  systemdPackage,
}: let
  unit = config.systemd.unitName;
  inherit (top.idr-lib) isSecret;
  isObject = value: lib.isAttrs value && !(value ? outPath) && !(isSecret value);
in rec {
  inherit unit;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  # The dynamic user, which names the state and runtime directories too, of
  # at most 31 characters, as user names are.
  instance =
    if builtins.match "[A-Za-z0-9_-]{1,20}" unit != null
    then "postgresql-${unit}"
    else "postgresql-${builtins.substring 0 16 (builtins.hashString "sha256" unit)}";
  state = "/var/lib/${instance}";
  runtime = "/run/${instance}";
  # Replicas share the login even when their systemd units have different names.
  exporterRole = "idr_monitor_${
    if config.idr.mesh.enable
    then config.idr.mesh.id
    else top.idr-lib.shortHash 12 unit
  }";
  exporterSocket = "${runtime}/private/exporter";
  pgdata = "${state}/${
    if config.idr.mesh.enable
    then "pgdata"
    else "standalone"
  }";
  # What the scripts and the wrapper read.
  configFile = "/etc/system-services/${unit}/postgresql.json";

  # Upstream configuration as JSON, where `settingsSecret` takes a secret at
  # any leaf; lists concatenate.
  json = atomTypes:
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      inherit atomTypes;
    })
    .json;

  # The secrets in a value of such settings, and the value with a marker in
  # place of each, which render.nu replaces with the secret's text.
  secretsIn = value:
    if isSecret value
    then [value]
    else if isObject value
    then lib.concatMap secretsIn (lib.attrValues value)
    else if lib.isList value
    then lib.concatMap secretsIn value
    else [];
  variable = secret: "IDR_SECRET_${builtins.substring 0 16 (builtins.hashString "sha256" (toString secret.path))}";
  marked = value:
    if isSecret value
    then "@@${variable value}@@"
    else if isObject value
    then lib.mapAttrs (_: marked) value
    else if lib.isList value
    then map marked value
    else value;
  # A generated secret: the template with the secrets of `value` in place.
  rendered = format: template: value: {
    secrets = lib.listToAttrs (map (secret: lib.nameValuePair (variable secret) secret) (lib.unique (secretsIn value)));
    exec = "${pkgs.writers.writeNu "idr-postgresql-render" (builtins.readFile ./scripts/render.nu)} ${format} ${template}";
  };

  # SQL's quoting of identifiers and literals.
  identifier = name: "\"${lib.replaceStrings ["\""] ["\"\""] name}\"";
  literal = text: "'${lib.replaceStrings ["'"] ["''"] text}'";
  # A clause of PostgreSQL's options, as `KEY value`; `bool` tells how a
  # boolean is written.
  clause = bool: key: value:
    if lib.isBool value
    then bool key value
    else if lib.isInt value
    then "${key} ${toString value}"
    else "${key} ${literal value}";
}
