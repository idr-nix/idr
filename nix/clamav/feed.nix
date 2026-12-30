{
  top,
  mirror ? null,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkIf mkOption types;
  publish = mirror != null;
  option =
    if publish
    then "idr.clamav-mirror"
    else "idr.clamav.feed";
  cfg =
    if publish
    then config.idr.clamav-mirror
    else config.idr.clamav;
  feed =
    if publish
    then cfg // {databases = {};}
    else cfg.feed;
  instance =
    if publish
    then mirror.instance
    else cfg.instance;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  format = import ./format.nix top;
  unit = config.systemd.unitName;
  escape = config.systemd.lib.escapeSystemdExecArgs;
  state = "/var/lib/${instance}";
  databaseDir =
    if publish
    then mirror.directory
    else cfg.databaseDir;

  # The installer and freshclam both replace files in the database directory.
  locked = args: escape ([(lib.getExe' pkgs.util-linux "flock") state] ++ args);

  changed = "/run/${instance}-databases/changed";
  program = pkgs.writers.writeNu "clamav-databases" (builtins.readFile ./feed.nu);
  # The unit runs the installer through this link, so that it cannot be built
  # with databases that fail the check.
  install = pkgs.runCommand "clamav-databases" {} ''
    ${program} check ${plan}
    ${lib.optionalString (publish && lib.hasPrefix "${builtins.storeDir}/" (toString feed.seed)) ''
      ${lib.getExe' cfg.package "clamscan"} --database=${lib.escapeShellArg feed.seed} --no-summary ${pkgs.emptyFile}
    ''}
    ln -s ${program} $out
  '';
  plan = pkgs.writers.writeJSON "clamav-databases.json" {
    inherit state changed publish;
    inherit (feed) seed databases;
    directory = databaseDir;
    clamscan = lib.getExe' cfg.package "clamscan";
    empty = pkgs.emptyFile;
  };

  # clamd installs its signal handlers late in its startup, and an earlier
  # SIGUSR2 ends it. Its SelfCheck finds a change that is not signalled here.
  notify = condition: let
    systemctl = lib.getExe' systemdPackage "systemctl";
    target = builtins.toJSON "${unit}.service";
  in
    pkgs.writers.writeNu "clamav-notify" ''
      if (${condition}) and ((^${systemctl} is-active --quiet ${target} | complete).exit_code == 0) {
        ^${systemctl} kill --kill-whom=main --signal=SIGUSR2 ${target}
      }
    '';

  # The same user and state directory as the reader.
  identity = {
    DynamicUser = true;
    User = instance;
    StateDirectory = instance;
    StateDirectoryMode = "0700";
    UMask = "0077";
  };

  reserved =
    ["DatabaseDirectory" "NotifyClamd" "OnUpdateExecute" "UpdateLogFile"]
    ++ lib.optionals publish ["DatabaseCustomURL" "TestDatabases"];
  # The values set for an option, whatever the case of its name.
  given = option: lib.attrValues (lib.filterAttrs (name: value: value != null && lib.toLower name == lib.toLower option) feed.settings);
  updater = "${instance}-freshclam";
  freshclamConf = "/run/${updater}/freshclam.conf";
  made = format.mk {
    inherit pkgs;
    inherit (cfg) package;
    program = "freshclam";
    settings =
      lib.optionalAttrs (lib.elem (feed.settings.PrivateMirror or null) [null []]) {
        DatabaseMirror = "database.clamav.net";
      }
      // lib.optionalAttrs publish {CompressLocalDatabase = true;}
      // feed.settings
      // lib.optionalAttrs publish {TestDatabases = true;}
      // {
        DatabaseDirectory = databaseDir;
        # Exit status 1 then means updated, 0 up to date and others failure.
        OnUpdateExecute = "EXIT_1";
      };
  };
  key = lib.optional (feed.clientKey != null) feed.clientKey;
  updaterDependencies =
    ["${unit}-databases.service" "network-online.target"]
    ++ lib.unique (made.restartTargets ++ map (s: s.restartTarget) key);
  credential = name: "/run/credentials/${unit}-freshclam.service/${name}";
in {
  _class = "service";
  key = toString ./feed.nix + lib.optionalString publish "#mirror";

  options = lib.setAttrByPath (lib.splitString "." option) ({
      seed = mkOption ({
          type =
            if publish
            then types.path
            else types.nullOr types.path;
          description = ''
            Directory of signed `*.cvd` databases, with their `.sign` files if any,
            that ClamAV can start from without a network. A database is copied only
            where the installed one is missing or older.
          '';
        }
        // lib.optionalAttrs (!publish) {default = null;});
      settings = mkOption {
        type = types.nullOr format.type;
        default =
          if publish
          then {}
          else null;
        example = {PrivateMirror = "https://clamav.example.com";};
        description = ''
          Settings of `freshclam.conf`, with secret references for credentials.
          Set it, to `{}` for the official mirror, to update the databases
          regularly. With `null`, nothing is downloaded.
        '';
      };
      interval = mkOption {
        type = types.str;
        default = "4h";
        description = ''
          Time between two update checks, as a systemd time span. A random delay
          of up to 10 minutes is added. The default alert on missed updates
          expects at least daily checks: with a longer interval, raise the
          threshold in the service's telemetry alert rules.
        '';
      };
      clientCertificate = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = "PEM client certificate that freshclam presents to a private mirror.";
      };
      clientKey = mkOption {
        type = types.nullOr top.idr-lib.types.secret;
        default = null;
        description = "PEM private key of `clientCertificate`.";
      };
    }
    // lib.optionalAttrs (!publish) {
      databases = mkOption {
        type = types.attrsOf types.path;
        default = {};
        example = lib.literalExpression ''{"local.ndb" = ./local.ndb;}'';
        description = ''
          Signature databases by file name, whose extension tells ClamAV the format.
          They replace installed files of the same name. A deployment loads changes
          into the running service and removes files that are no longer declared.
        '';
      };
    });

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = feed.seed != null || feed.databases != {};
          message = "Set idr.clamav.feed.seed or idr.clamav.feed.databases, so that ClamAV ${unit} can start without a download.";
        }
        {
          assertion = lib.all (name: builtins.match "[^/.][^/]*" name != null) (lib.attrNames feed.databases);
          message = "Name each of idr.clamav.feed.databases of ClamAV ${unit} as a plain file, such as local.ndb.";
        }
        {
          assertion = (feed.clientCertificate == null) == (feed.clientKey == null);
          message = "Set ${option}.clientCertificate and clientKey of ClamAV ${unit} together.";
        }
        {
          assertion = feed.clientKey == null || feed.settings != null;
          message = "Set ${option}.settings to use the client certificate of ClamAV ${unit}.";
        }
      ];

      systemd.services.databases = {
        description = "Install signature databases of ClamAV ${unit}";
        wantedBy = ["${unit}.service"];
        before = ["${unit}.service"];
        serviceConfig =
          identity
          // {
            Type = "oneshot";
            # A deployment restarts only an active unit when it changes.
            RemainAfterExit = true;
            RuntimeDirectory = "${instance}-databases";
            RuntimeDirectoryMode = "0700";
            PrivateNetwork = true;
            ExecStart = locked ["${install}" "${plan}"];
            ExecStartPost = mkIf (!publish) "+${notify "${builtins.toJSON changed} | path exists"}";
          };
      };
    }

    (mkIf (feed.settings != null) {
      assertions = [
        {
          assertion =
            if publish
            then lib.all (key: given key == []) reserved
            else lib.intersectLists reserved (lib.attrNames feed.settings) == [];
          message = "Leave ${lib.concatStringsSep ", " reserved} out of ${option}.settings of ClamAV ${unit}.";
        }
        {
          assertion = lib.all (name: builtins.match "[A-Za-z0-9]+" name != null) (lib.attrNames feed.settings);
          message = "Name each of ${option}.settings of ClamAV ${unit} as an option of freshclam.conf, with only letters and digits.";
        }
        {
          assertion = lib.all top.idr-lib.isSecret (given "HTTPProxyPassword");
          message = "Set HTTPProxyPassword in ${option}.settings of ClamAV ${unit} to a single secret, such as config.idr.secrets.<name>: a plain value would enter the Nix store.";
        }
        {
          assertion = given "HTTPProxyServer" == [] || given "HTTPProxyUsername" == [] || given "HTTPProxyPassword" != [];
          message = "Set HTTPProxyPassword in ${option}.settings of ClamAV ${unit}: freshclam requires it with HTTPProxyUsername.";
        }
      ];
      idr.secrets-used = made.secrets ++ key;
      idr.network.units = ["freshclam"];

      systemd.services.freshclam = {
        description = "Update signature databases of ClamAV ${unit}";
        wants = updaterDependencies;
        after = updaterDependencies;
        # A deployment does not repeat a running update and wait for it.
        restartIfChanged = false;
        environment = mkIf (feed.clientKey != null) {
          FRESHCLAM_CLIENT_CERT = credential "client-certificate";
          FRESHCLAM_CLIENT_KEY = credential "client-key";
        };
        serviceConfig =
          identity
          // {
            Type = "oneshot";
            RuntimeDirectory = updater;
            RuntimeDirectoryMode = "0700";
            LoadCredential =
              made.credentials
              ++ lib.optional (feed.clientCertificate != null) "client-certificate:${feed.clientCertificate}"
              ++ map (s: "client-key:${toString s.path}") key;
            ExecStartPre = made.render freshclamConf;
            ExecStart = locked [(lib.getExe' cfg.package "freshclam") "--config-file=${freshclamConf}"];
            SuccessExitStatus = 1;
            ExecStartPost = escape [(lib.getExe' pkgs.coreutils "touch") "${state}/freshclam-success"];
            ExecStopPost = mkIf (!publish) "+${notify ''$env.EXIT_STATUS? == "1"''}";
            # An installation during a deployment waits for the lock.
            TimeoutStartSec = lib.mkDefault "1h";
          };
      };

      systemd.timers.freshclam = {
        wantedBy = ["timers.target"];
        timerConfig = {
          OnActiveSec = "1min";
          OnUnitInactiveSec = feed.interval;
          RandomizedDelaySec = "10min";
        };
      };
    })
  ];
}
