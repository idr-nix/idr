# pgBackRest: the members archive WAL, and a loop unit takes the backups
# that are due on the primary. The module passes its own options as
# environment, which takes precedence over pgbackrest.conf; the file holds
# the declared settings, secrets included, and every command reads it anew.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.postgresql;
  backup = cfg.pgbackrest;
  mesh = config.idr.mesh.enable;
  shared = import ./shared.nix {inherit top lib config systemdPackage;};
  inherit (shared) pkgs instance state runtime pgdata;
  package =
    if lib.versionAtLeast cfg.package.version "19"
    then top.self.packages.${pkgs.stdenv.hostPlatform.system}.pgbackrest
    else pkgs.pgbackrest;
  # pgBackRest reads pg_control itself. Check the pair before deploying
  # a major that the archiver may not understand.
  pgbackrest = pkgs.runCommand "pgbackrest-validated" {} ''
    ${cfg.package}/bin/initdb --no-sync --locale=C -D "$PWD/data"
    ${lib.getExe package} stanza-create --no-online --stanza=check --pg1-path="$PWD/data" --repo1-path="$PWD/repo" --log-level-file=off
    ln -s ${lib.getExe package} "$out"
  '';
  conf = config.idr.secrets.pgbackrest;
  value = types.oneOf [types.bool types.int types.str (types.listOf types.str) top.idr-lib.types.settingsSecret];
  iniValue = value:
    if value == true
    then "y"
    else if value == false
    then "n"
    else toString value;
  template = pkgs.writeText "${instance}-pgbackrest.conf" (lib.concatStrings (lib.mapAttrsToList (section: options:
    "[${section}]\n"
    + lib.concatStrings (lib.mapAttrsToList (key: value: lib.concatMapStrings (item: "${key}=${iniValue item}\n") (lib.toList value)) options)
    + "\n")
  (shared.marked backup.settings)));
  environment = {
    PGBACKREST_CONFIG = conf.path;
    PGBACKREST_STANZA =
      if mesh
      then config.idr.mesh.id
      else instance;
    PGBACKREST_PG1_PATH = pgdata;
    PGBACKREST_PG1_PORT = toString cfg.port;
    PGBACKREST_PG1_SOCKET_PATH = runtime;
    PGBACKREST_PG1_USER = "postgres";
    PGBACKREST_LOCK_PATH = "${state}/pgbackrest/lock";
    PGBACKREST_SPOOL_PATH = "${state}/pgbackrest/spool";
    PGBACKREST_LOG_PATH = "${state}/pgbackrest/log";
    PGBACKREST_LOG_LEVEL_FILE = "off";
  };
  age = default:
    mkOption {
      type = types.nullOr (types.strMatching "[1-9][0-9]*[hd]");
      inherit default;
      description = "Age, in hours (`<n>h`) or days (`<n>d`), after which a backup of this type is due; null for none.";
    };
  seconds = age:
    if age == null
    then null
    else let
      parts = builtins.match "([0-9]+)([hd])" age;
    in
      lib.toInt (lib.head parts)
      * (
        if lib.elemAt parts 1 == "h"
        then 3600
        else 86400
      );
  loop = pkgs.writers.writeNu "idr-postgresql-backup" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [package])];
  } (builtins.readFile ./scripts/backup.nu);
in {
  imports = [
    (top.idr-lib.blockSecretRotation "pgBackRest on ${config.systemd.unitName} needs the repository cipher passphrase to restore backups."
      (lib.optionals backup.enable (lib.concatMap (section:
        shared.secretsIn (lib.filterAttrs (key: _: lib.hasSuffix "-cipher-pass" key) section))
      (lib.attrValues backup.settings))))
  ];
  options.idr.postgresql.pgbackrest = {
    enable = lib.mkEnableOption "WAL archiving and backups with pgBackRest";
    settings = mkOption {
      type = types.attrsOf (types.attrsOf value);
      default = {};
      example = lib.literalExpression ''
        {
          global = {
            repo1-type = "s3";
            repo1-s3-bucket = "backups";
            repo1-s3-key = "AKIAIOSFODNN7EXAMPLE";
            repo1-s3-key-secret = {sopsFile = ./backup.enc.json; key = "secret";};
            repo1-retention-full = 4;
          };
        }
      '';
      description = ''
        pgbackrest.conf by section, `global`, `global:<command>` or the
        stanza, which is the service's mesh ID or the standalone service's
        local user name. A `settingsSecret` takes a
        secret of one line; a list repeats the option. The module sets the
        stanza, the data directory, the socket and its own paths. A
        repository in the file system, pgBackRest's default type, needs a
        directory that the service's dynamic user may write through a group.
        Give both the main unit and the backup loop that group in
        `SupplementaryGroups` and the directory in `ReadWritePaths`:
        `systemd.service.serviceConfig` and
        `systemd.services.backup.serviceConfig`.
      '';
    };
    every = {
      full = age "7d";
      diff = age "1d";
      incr = age null;
    };
  };

  config = lib.mkIf backup.enable {
    idr.secrets.pgbackrest = shared.rendered "ini" template backup.settings;
    idr.secrets-used = shared.secretsIn backup.settings;

    idr.postgresql.patroni.settings = {
      postgresql.parameters.archive_mode = lib.mkIf (!mesh) "on";
      postgresql.parameters.archive_command = "${pgbackrest} archive-push %p";
      # A replica that falls behind the primary's WAL catches up from the
      # archive.
      postgresql.recovery_conf = lib.mkIf mesh {
        restore_command = "${pgbackrest} archive-get %f \"%p\"";
      };
      # A restore through Patroni's custom bootstrap, which passes the
      # method's other keys as `--key=value`; the command line takes
      # precedence over the environment, as for `stanza`.
      bootstrap.pgbackrest = lib.mkIf mesh {
        command = lib.mkDefault "${pgbackrest} restore";
        keep_existing_recovery_conf = lib.mkDefault true;
        no_params = lib.mkDefault true;
      };
    };

    idr.postgresql.internal.backup = {
      every = lib.mapAttrs (_: seconds) backup.every;
      metrics = "${state}/backup.prom";
    };

    systemd.service = {
      inherit environment;
      # The wrapper's programs too.
      path = [package];
      serviceConfig.SupplementaryGroups = [conf.group];
    };

    idr.telemetry.metrics.pgbackrest = {
      format = "prometheus";
      file = cfg.internal.backup.metrics;
    };
    idr.mesh.units = lib.optional mesh "backup";
    idr.network.units = lib.optional (!mesh) "backup";
    systemd.services.backup = {
      description = "pgBackRest backups of ${config.systemd.unitName}";
      wantedBy = lib.optional (!mesh) "${config.systemd.unitName}.service";
      partOf = lib.optional (!mesh) "${config.systemd.unitName}.service";
      after = lib.optional (!mesh) "${config.systemd.unitName}.service";
      inherit environment;
      serviceConfig = {
        ExecStart = "${loop} ${shared.configFile}";
        ExecStopPost = "${lib.getExe' pkgs.coreutils "rm"} -f ${cfg.internal.backup.metrics}";
        DynamicUser = true;
        User = instance;
        Group = instance;
        SupplementaryGroups = [conf.group];
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        Restart = "always";
        RestartSec = 30;
      };
    };
  };
}
