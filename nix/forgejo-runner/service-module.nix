top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  cfg = config.idr.forgejo-runner;
  hook = cfg.webhook;
  hookSecrets = lib.optionals (hook != null) hook.secrets;
  hookCredentials =
    lib.imap0 (index: secret: {
      name = "webhook-${toString index}";
      inherit (secret) path;
    })
    hookSecrets;
  maxInterval = lib.max cfg.pollInterval (hook.idleInterval or 0);
  unit = config.systemd.unitName;
  instance = "forgejo-runner-${top.idr-lib.shortHash 16 unit}";
  runtime = "/run/${instance}";
  socket = "${runtime}/job.sock";
  dispatcher = lib.getExe top.self.packages.${system}.idr-forgejo-runner;
  inherit
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    })
    json
    ;
  rendered = top.idr-lib.secretSettings {
    inherit pkgs;
    name = instance;
    settings = cfg.settings;
  };
  inherit (cfg.scope) repository organization user global;
  scope =
    if repository != null
    then "repos/${repository}"
    else if organization != null
    then "orgs/${organization}"
    else if user
    then "user"
    else "admin";
  url = types.strMatching "https?://[^/@?#[:space:]]+(/[^?#[:space:]]*)?";
  endpoint = "${lib.removeSuffix "/" cfg.url}/api/v1/${scope}/actions/runners";
  labels = cfg.settings.runner.labels or [];
  names =
    if lib.isAttrs labels && !top.idr-lib.isSecret labels
    then lib.attrNames labels
    else if lib.isList labels && lib.all lib.isString labels
    then map (label: lib.head (lib.splitString "?" (lib.head (lib.splitString ":" label)))) labels
    else [];
  plan = pkgs.writers.writeJSON "${instance}.json" {
    inherit unit socket endpoint;
    url = lib.removeSuffix "/" cfg.workerUrl;
    inherit (cfg) capacity pollInterval;
    webhook =
      if hook == null
      then null
      else {
        inherit (hook) address port idleInterval;
        credentials = map (file: file.name) hookCredentials;
      };
    labels = names;
    registry = top.idr-lib.shortHash 24 endpoint;
  };
  worker =
    pkgs.writers.writeNu "forgejo-one-job" {
      makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath cfg.packages)];
    } ''
      let job = open job.json
      $job.token | save --raw token
      $job.settings | to json --raw | save --raw settings.json
      $env.HOME = $env.PWD
      exec ${lib.getExe cfg.package} one-job --config settings.json --url $job.url --uuid $job.uuid --token-url $"file:($env.PWD)/token" --handle $job.handle
    '';
  job = {
    argv = [(toString worker)];
    inputs = ["job.json"];
    onAccepted = toString (pkgs.writers.writeNu "accepted" ''
      def main [id: string] {
        exec ${dispatcher} notify accepted $id
      }
    '');
    onStarted = toString (pkgs.writers.writeNu "started" ''
      exec ${dispatcher} notify started
    '');
  };
  launch = cfg.executor job;
  segment = types.strMatching "[a-zA-Z0-9_-][a-zA-Z0-9_.-]*";
  own = ''source=${builtins.toJSON unit},endpoint="files"'';
  pool = "Forgejo Runner {{ $labels.source }} on {{ $labels.machine }}";
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    (lib.modules.importApply ../mesh/service-module.nix top)
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${instance}";};})
  ];

  options.idr.forgejo-runner = {
    url = mkOption {
      type = url;
      description = "Forgejo base URL reachable from the dispatcher, including any subpath.";
    };
    workerUrl = mkOption {
      type = url;
      default = cfg.url;
      defaultText = lib.literalExpression "config.idr.forgejo-runner.url";
      description = "Forgejo address used by the runner when the execution environment has a different route.";
    };
    scope = {
      repository = mkOption {
        type = types.nullOr (types.strMatching "[a-zA-Z0-9_-][a-zA-Z0-9_.-]*/[a-zA-Z0-9_.-]+");
        default = null;
        description = "Register runners only for this owner/repository.";
      };
      organization = mkOption {
        type = types.nullOr segment;
        default = null;
        description = "Register runners for all repositories of this organization.";
      };
      user = lib.mkEnableOption "runners for repositories of the API token's owner";
      global = lib.mkEnableOption "runners for the entire Forgejo instance";
    };
    token = mkOption {
      type = top.idr-lib.types.secret;
      description = "Forgejo API token with access to list jobs and register and retire runners in the selected scope. Only the dispatcher receives it.";
    };
    capacity = mkOption {
      type = types.ints.positive;
      default = 1;
      description = "Maximum simultaneous executor invocations on this instance, including submissions waiting for resources.";
    };
    pollInterval = mkOption {
      type = types.ints.positive;
      default = 5;
      description = "Seconds between active requests for matching Forgejo jobs, shared by all slots. Also used while idle without a webhook.";
    };
    webhook = mkOption {
      type = types.nullOr (types.submodule {
        options = {
          address = mkOption {
            type = top.idr-lib.types.ipAddress;
            default = "127.0.0.1";
            description = "Address for signed Forgejo POST requests to /webhook in the dispatcher's private namespace.";
          };
          port = mkOption {
            type = types.ints.between 1 65535;
            default = 9700;
            description = "Private HTTP port for Forgejo job notifications.";
          };
          secrets = mkOption {
            type = types.nonEmptyListOf top.idr-lib.types.secret;
            description = "Webhook signing secrets accepted during delivery. Include both values while rotating the secret in Forgejo.";
          };
          idleInterval = mkOption {
            type = types.ints.positive;
            default = 300;
            description = "Seconds between idle queue checks to recover missed notifications.";
          };
        };
      });
      default = null;
      description = "Wake on signed waiting and cancelled job events from Forgejo. By default no HTTP listener is created.";
    };
    package = mkOption {
      type = types.package;
      default = pkgs.forgejo-runner;
      defaultText = lib.literalExpression "pkgs.forgejo-runner";
      description = "Forgejo Runner with one-job and --handle support.";
    };
    packages = mkOption {
      type = types.listOf types.package;
      default = with pkgs; [bash coreutils gnused gawk gnugrep curl gitMinimal nodejs];
      defaultText = lib.literalExpression "with pkgs; [bash coreutils gnused gawk gnugrep curl gitMinimal nodejs]";
      description = "Tools on the PATH of the runner and its host steps, included in the worker command's Nix closure.";
    };
    settings = mkOption {
      type = types.lazyAttrsOf json;
      default = {};
      description = "Native Forgejo Runner settings, including runner.labels. Runtime secrets in the settings travel with each job. The dispatcher supplies the connection and limits each runner to one job.";
    };
    executor = mkOption {
      type = types.uniq (types.functionTo (types.addCheck (types.listOf types.str) (args: args != [] && lib.hasPrefix "/" (lib.head args))));
      default = job: job.argv;
      defaultText = lib.literalExpression "job: job.argv";
      description = ''
        Function receiving argv, inputs (private file names relative to the working
        directory), and the onAccepted and onStarted callback executables. Return
        a foreground command and arguments. Stage the inputs and command closure,
        run argv in the directory containing the inputs, forward termination
        and wait for completion. The default runs trusted workflows locally.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give Forgejo Runner ${unit} a mesh ID or a private network namespace.";
      }
      {
        assertion =
          lib.count lib.id [global user (organization != null) (repository != null)]
          == 1
          && (repository == null || !lib.elem (baseNameOf repository) ["." ".."]);
        message = "Choose exactly one Forgejo Runner scope on ${unit}: repository (owner/repo), organization, user or global.";
      }
      {
        assertion = names != [] && lib.all (s: builtins.match "[^,[:space:]]+" s != null) names;
        message = "Declare nonempty Forgejo Runner settings.runner.labels on ${unit} without spaces or commas in label names.";
      }
      {
        assertion = !(cfg.settings ? server.connections) && (cfg.settings.runner.capacity or 1) == 1;
        message = "Forgejo Runner ${unit} manages one-job connections. Omit settings.server.connections and use idr.forgejo-runner.capacity for concurrency.";
      }
      {
        assertion = !(cfg.settings ? cache.secret) || top.idr-lib.isSecret cfg.settings.cache.secret;
        message = "Use a runtime secret for the Forgejo Runner cache secret on ${unit}.";
      }
    ];

    idr.forgejo-runner.settings.cache.enabled = lib.mkDefault false;
    idr.secrets-used = [cfg.token] ++ hookSecrets ++ rendered.secrets;
    idr.secrets-restarts = lib.unique (map (s: s.restartTarget) ([cfg.token] ++ hookSecrets) ++ rendered.restartTargets);
    idr.network.restartOnAddressChange = lib.mkDefault (hook != null && !lib.elem hook.address ["0.0.0.0" "::" "127.0.0.1" "::1"]);
    idr.network.units = ["job@"];
    # A runner joining a singleton's namespace stops with its owner.
    idr.telemetry.labels.workload = config.idr.network.namespace;
    idr.telemetry.metrics.dispatch = {
      format = "prometheus";
      file = "${runtime}/dispatch.prom";
    };
    idr.telemetry.alerts.idr-forgejo-runner.rules = lib.mkIf config.idr.telemetry.collecting (lib.mapAttrsRecursive (_: lib.mkDefault) {
      IdrForgejoRunnerUnavailable = {
        expr = ''
          up{${own}} unless on (machine, source)
          (time() - idr_forgejo_runner_last_success_seconds{${own}} < ${toString (3 * maxInterval + 60)})
          unless on (machine, workload)
          (idr_mesh_workload_singleton{source="idr-mesh"} == 1 and idr_mesh_workload_active{source="idr-mesh"} == 0)
        '';
        for = "2m";
        annotations.summary = "${pool} cannot dispatch jobs or has stopped reporting.";
      };
      IdrForgejoRunnerDelayed = {
        expr = "idr_forgejo_runner_oldest_queued_seconds{${own}} > 900 or idr_forgejo_runner_poll_duration_seconds{${own}} > 30";
        for = "2m";
        annotations.summary = "${pool} has a long scheduler wait or slow queue checks.";
      };
      IdrForgejoRunnerCost = {
        expr = "rate(idr_forgejo_runner_cpu_seconds_total{${own}}[5m]) > 0.2";
        for = "5m";
        annotations.summary = "The dispatcher of ${pool} uses over a fifth of a CPU.";
      };
      IdrForgejoRunnerExecutorFailed = {
        expr = "increase(idr_forgejo_runner_executor_errors_total{${own}}[10m]) >= 3";
        annotations.summary = "The executor of ${pool} repeatedly failed.";
      };
    });

    process.argv = [dispatcher "dispatch" plan];
    systemd.service = {
      description = "Dispatch Forgejo jobs for ${unit}";
      requires = ["${unit}-job.socket"];
      after = ["${unit}-job.socket"];
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        RuntimeDirectory = instance;
        RuntimeDirectoryMode = "0700";
        RuntimeDirectoryPreserve = "restart";
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        WorkingDirectory = runtime;
        LoadCredential = ["token:${cfg.token.path}"] ++ map (file: "${file.name}:${file.path}") hookCredentials ++ rendered.credentials;
        AmbientCapabilities = lib.optional (hook != null && hook.port < 1024) "CAP_NET_BIND_SERVICE";
        ExecStartPre = [(rendered.render "${runtime}/settings.json")];
        TimeoutStopSec = lib.mkDefault "3h";
      };
    };

    # Only the dispatcher can traverse its private runtime directory.
    # Each connection gets a fresh service identity without the API credential.
    systemd.sockets.job = {
      partOf = ["${unit}.service"];
      socketConfig = {
        # DynamicUser leaves the public symlink dangling on a full stop.
        # The socket starts first, so create its parent on the private side.
        ListenStream = "/run/private/${instance}/job.sock";
        Accept = true;
        DirectoryMode = "0700";
        SocketMode = "0666";
        RemoveOnStop = true;
        MaxConnections = cfg.capacity;
      };
    };
    systemd.services."job@" = {
      description = "Execute one Forgejo job for ${unit}";
      restartIfChanged = false;
      unitConfig.CollectMode = "inactive-or-failed";
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        PrivateTmp = "disconnected";
        ExecStart = config.systemd.lib.escapeSystemdExecArgs ([dispatcher "worker"] ++ launch);
        StandardInput = "socket";
        StandardOutput = "socket";
        StandardError = "journal";
        Restart = "no";
        TimeoutStopSec = 30;
        # Host steps may include JavaScript actions that use the Node.js JIT.
        MemoryDenyWriteExecute = lib.mkOverride 999 false;
      };
    };
  };
}
