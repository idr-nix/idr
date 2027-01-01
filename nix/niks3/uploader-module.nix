top: {
  config,
  lib,
  options,
  pkgs,
  utils,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.niks3-upload;
  flags = import ./flags.nix {
    inherit lib;
    inherit (top) idr-lib;
  };
  hookExe = lib.getExe' cfg.package "niks3-hook";
  unit = name: "idr-niks3-upload-${name}";
  # Named, so that the Nix daemon can allow it, within the 31 characters of a
  # user name.
  workerUser = name: "idr-n3-${builtins.substring 0 16 (builtins.hashString "sha256" name)}";
  socket = name: "/run/${unit name}.sock";
  rendered = lib.mapAttrs (name: target: flags.render (unit name) target.settings) cfg.targets;
  hookTargets =
    lib.mapAttrsToList (name: target: {
      pattern = target.derivationPattern;
      socket = socket name;
    })
    cfg.targets;
  patterns = lib.filter (pattern: pattern != null) (map (target: target.pattern) hookTargets);
  # Nix runs no further build once its post-build hook fails, so a pattern
  # that Nushell cannot compile fails the system's build instead.
  checkPatterns =
    pkgs.buildPackages.writers.writeNu "idr-niks3-derivation-patterns" {
      check = "${lib.getExe pkgs.buildPackages.nushell} --no-config-file";
    } ''
      for pattern in (${builtins.toJSON (builtins.toJSON patterns)} | from json) {
        "" =~ $pattern
      }
    '';
  hook = pkgs.writers.writeNu "idr-niks3-post-build" ''
    def --wrapped main [...args: string] {
      let before = ${builtins.toJSON (map (file: "${file}") cfg.beforeHooks)}
      let after = ${builtins.toJSON (map (file: "${file}") cfg.afterHooks)}
      let targets = ${builtins.toJSON (builtins.toJSON hookTargets)} | from json
      let derivation = $env.DRV_PATH? | default ""

      for hook in $before { ^$hook ...$args }
      for target in $targets {
        if $target.pattern == null or $derivation =~ $target.pattern {
          ^${hookExe} send --socket $target.socket
        }
      }
      for hook in $after { ^$hook ...$args }
    }
  '';
in {
  key = toString ./uploader-module.nix;

  options.idr.niks3-upload = {
    package = mkOption {
      type = types.package;
      default = pkgs.niks3;
      defaultText = lib.literalExpression "pkgs.niks3";
      description = "The niks3 package, with `niks3-hook`.";
    };
    beforeHooks = mkOption {
      type = types.listOf types.path;
      default = [];
      description = "Other Nix post-build hooks, run before the builds are queued.";
    };
    afterHooks = mkOption {
      type = types.listOf types.path;
      default = [];
      description = "Other Nix post-build hooks, run after the builds are queued.";
    };
    targets = mkOption {
      type = types.attrsOf (types.submodule ({name, ...}: {
        options = {
          derivationPattern = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            example = "-project-release-[^/]+[.]drv$";
            description = "Regular expression in Nushell's syntax, searched for in the path of a build's derivation, that selects the builds whose outputs this target uploads. Null selects every build.";
          };
          settings = mkOption {
            inherit (flags) type;
            example = lib.literalExpression ''
              {
                server-url = "https://cache.example.com";
                auth-token-path = config.idr.secrets.cache-upload-token;
              }
            '';
            description = ''
              Flags of `niks3-hook serve`, by their names without the leading
              dashes. A list repeats the flag and `null` leaves it out. A
              flag that names a file also takes a secret, or a Nix path for a
              public file. IDR sets `socket` and `db-path`.
            '';
          };
        };
        config.settings = {
          socket = socket name;
          db-path = "/var/lib/${unit name}/queue.db";
          # A stop leaves the uploads that take longer in the queue.
          drain-timeout = lib.mkDefault "20s";
        };
      }));
      default = {};
      description = "Upload queues of this machine's Nix daemon, each for one cache.";
    };
  };

  config = lib.mkIf (cfg.targets != {}) (lib.mkMerge [
    (lib.optionalAttrs (options ? idr.telemetry) {
      idr.telemetry.sources.idr-niks3-upload = {
        units = lib.concatMap (name: ["${unit name}.socket" "${unit name}.service"]) (lib.attrNames cfg.targets);
        # The rulers need a group of one name alike from every machine, so
        # the rules tell the targets apart by their units.
        alerts.idr-niks3-upload = lib.mkIf config.idr.telemetry.collecting {
          language = "logql";
          rules = let
            # The worker escapes quotes inside a field, so msg=" matches only
            # the message itself and no text within an error.
            logged = pattern: range: ''sum by (machine, source, unit) (count_over_time({source="idr-niks3-upload",job="journal"} |~ `${pattern}` ${range}))'';
            worker = "{{ $labels.unit }} on {{ $labels.machine }}";
          in
            lib.mapAttrsRecursive (_: lib.mkDefault) {
              IdrNiks3UploadFailing = let
                failed = logged ''msg="(Upload failed|Cannot stat store path)'';
              in {
                # One failed batch logs a line for each of its paths, so their
                # number tells nothing. The 10-minute range is shorter than
                # the wait, so a single short burst stays quiet. Retries back
                # off for up to 15 minutes, and a slow upload can take over
                # five more to fail. The 25-minute ranges span such gaps.
                expr = "${failed "[10m]"} or (${failed "[25m]"} and ${failed "[25m] offset 25m"})";
                for = "15m";
                annotations.summary = "${worker} keeps failing to upload store paths to its niks3 cache. It retries them from its queue.";
              };
              IdrNiks3UploadQueueFailing = let
                queueFailed = ''msg="Failed to (queue paths|fetch batch from queue|remove paths from queue|requeue paths)'';
                # The worker reports invalid flags before it sets up its
                # logger, in the default format of Go: a date, a time, the
                # level and the message without msg=.
                fatal = ''msg="Fatal error|^[0-9/]+ [0-9:]+ ERROR Fatal error '';
              in {
                expr = "${logged "${queueFailed}|${fatal}" "[30m]"} > 0";
                annotations.summary = "${worker} could not start, or an operation on its upload queue failed. Builds may be missing from its niks3 cache.";
              };
              IdrNiks3UploadPathGone = {
                expr = "${logged ''msg="Store path no longer exists'' "[1h]"} > 0";
                annotations.summary = "${worker} dropped store paths that no longer exist from its queue. Garbage collection may have removed them before their upload.";
              };
            };
        };
      };
    })
    # The queues survive the root reset. A dynamic user's state is below
    # /var/lib/private.
    (lib.optionalAttrs (options.environment ? persistence) {
      environment.persistence = lib.mkIf (config.idr.preset.impermanence.enable or false) {
        ${config.idr.preset.impermanence.persistDir or "/persist"}.directories =
          map (name: {
            directory = "/var/lib/private/${unit name}";
            user = "root";
            group = "root";
            mode = "0700";
          })
          (lib.attrNames cfg.targets);
      };
    })
    {
      assertions = lib.concatLists (lib.mapAttrsToList (name: target: [
          {
            assertion = builtins.match "[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}" name != null;
            message = "idr.niks3-upload.targets.${name}: the name must be at most 32 letters, digits, `_` and `-`.";
          }
          {
            assertion = (target.settings.server-url or null) != null;
            message = "idr.niks3-upload.targets.${name}: settings needs server-url.";
          }
          {
            assertion = (target.settings.auth-token or null) == null;
            message = "idr.niks3-upload.targets.${name}: give the token as a file, in settings.auth-token-path.";
          }
        ])
        cfg.targets);
      idr.secrets-used = lib.concatMap (target: target.secrets) (lib.attrValues rendered);
      # The worker reads most of its files when it starts, so it restarts for
      # a changed secret. It reads its token's file again while it runs, and
      # so finds a new token without a restart.
      idr.secrets-restarts = lib.concatLists (lib.mapAttrsToList (name: target:
        map (secret: {
          service = unit name;
          target = secret.restartTarget;
        })
        (flags.render (unit name) (removeAttrs target.settings ["auth-token-path"])).secrets)
      cfg.targets);
      nix.settings.post-build-hook = toString hook;
      system.checks = lib.optional (patterns != []) checkPatterns;
      nix.settings.extra-allowed-users = lib.mkAfter (map workerUser (lib.attrNames cfg.targets));

      systemd.sockets = lib.mapAttrs' (name: _:
        lib.nameValuePair (unit name) {
          wantedBy = ["sockets.target"];
          listenStreams = [(socket name)];
          socketConfig = {
            # The daemon runs the post-build hook as its own user.
            SocketUser = config.nix.daemonUser;
            SocketMode = "0600";
            RemoveOnStop = true;
          };
        })
      cfg.targets;
      systemd.services = lib.mapAttrs' (name: _: let
        id = unit name;
        made = rendered.${name}.restarts;
      in
        lib.nameValuePair id {
          description = "niks3 upload queue ${name}";
          # A deployment restarts a changed worker instead of stopping its
          # socket with it, so that a build that ends meanwhile still reaches
          # the queue.
          stopIfChanged = false;
          # The queue is kept below a mount on a machine that resets its root.
          unitConfig.RequiresMountsFor = "/var/lib/private/${id}";
          requires = ["${id}.socket"];
          wants = ["nix-daemon.socket" "network-online.target"] ++ made;
          after = ["nix-daemon.socket" "${id}.socket" "network-online.target"] ++ made;
          # Uploads what the queue kept over a reboot, without waiting for a
          # build.
          wantedBy = ["multi-user.target"];
          # The worker reads the path metadata that this Nix prints.
          path = [pkgs.nix];
          environment = {
            NIX_REMOTE = "daemon";
            XDG_CACHE_HOME = "/var/cache/${id}";
          };
          serviceConfig = {
            ExecStart = utils.escapeSystemdExecArgs ([hookExe "serve"] ++ rendered.${name}.ownArgs);
            SupplementaryGroups = rendered.${name}.groups;
            DynamicUser = true;
            User = workerUser name;
            StateDirectory = id;
            StateDirectoryMode = "0700";
            CacheDirectory = id;
            UMask = "0077";
            Restart = "on-failure";
            RestartSec = "5s";
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            NoNewPrivileges = true;
            RestrictNamespaces = true;
          };
        })
      cfg.targets;
    }
  ]);
}
