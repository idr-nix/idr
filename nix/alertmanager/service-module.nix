# Alertmanager's configuration lives in the store. Its file-valued fields
# name the paths where it reads secrets at runtime.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isSecret;
  cfg = config.idr.alertmanager;
  mesh = config.idr.mesh;
  replicas = cfg.replicas.enable && mesh.enable;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  alertmanager = lib.getExe' cfg.package "alertmanager";
  startReplica = pkgs.writers.writeNu "idr-alertmanager-replica" (builtins.readFile ./start-replica.nu);
  gossipPort = 9094;
  gossipPeer = "${mesh.id}.mesh:${toString gossipPort}";

  # idr's systemd module names the unit; without it, the directory of the
  # configuration data has its name.
  unit = config.systemd.unitName or (baseNameOf (dirOf config.configData."alertmanager.json".path));
  # The dynamic user and state directory, of at most 31 characters, as user
  # names are.
  instance =
    if builtins.match "[A-Za-z0-9_-]{1,18}" unit != null
    then "alertmanager-${unit}"
    else "alertmanager-${builtins.substring 0 16 (builtins.hashString "sha256" unit)}";
  # Silences and the notification log.
  state = "/var/lib/${instance}";
  http = "http://127.0.0.1:${toString cfg.port}";
  own = ''source=${builtins.toJSON unit},endpoint="alertmanager"'';
  alerts =
    {
      IdrAlertmanagerDeliveryFailed = {
        expr = ''sum by (source, integration) (increase(alertmanager_notifications_failed_total{${own}}[10m])) > 0'';
        labels.severity = "page";
        annotations.summary = "Alertmanager ${unit} failed to send notifications via {{ $labels.integration }}.";
      };
    }
    // lib.optionalAttrs (replicas && cfg.replicas.minimumMembers != null) {
      IdrAlertmanagerClusterSplit = {
        expr = ''min by (source) (alertmanager_cluster_members{${own}}) < ${toString cfg.replicas.minimumMembers}'';
        for = "10m";
        annotations.summary = "A replica of Alertmanager ${unit} sees only {{ $value }} members. Check gossip and peer connectivity.";
      };
    };

  inherit
    (top.idr-lib.types.jsonMergedBy {
      description = "list of Alertmanager configuration values";
      atomTypes = [top.idr-lib.types.settingsSecret];
      key = _: null;
    })
    json
    ;

  isObject = value: lib.isAttrs value && !(value ? outPath) && !(isSecret value);
  # Each secret in the settings, with its place and the field that holds it.
  secretsAt = place: field: value:
    if isSecret value
    then [{inherit place field value;}]
    else if isObject value
    then lib.concatLists (lib.mapAttrsToList (name: secretsAt "${lib.optionalString (place != "") "${place}."}${name}" name) value)
    else if lib.isList value
    then lib.concatLists (lib.imap0 (index: secretsAt "${place}[${toString index}]" field) value)
    else [];
  found = secretsAt "" null cfg.settings;
  secrets = lib.unique (map (entry: entry.value) found);
  # Alertmanager reads a secret from a file where a field named `*_file`
  # gives its path, and a header's values from the files that
  # `http_headers.<name>.files` lists. Anywhere else the secret would have
  # to be written into the configuration, which is in the store.
  misplaced = map (entry: entry.place) (lib.filter (entry: entry.field == null || !(lib.hasSuffix "_file" entry.field || entry.field == "files")) found);

  configuration = pkgs.writeTextFile {
    name = "${instance}.json";
    text = builtins.toJSON (top.idr-lib.mapSettingsSecrets (secret: toString secret.path) cfg.settings);
    # amtool does not open the files that the `*_file` fields name, which
    # do not exist here.
    checkPhase = lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''
      ${lib.getExe' cfg.package "amtool"} check-config "$target"
    '';
  };

  # The launcher adds the replica addresses after process.argv is evaluated.
  runtimeFlags = lib.optionals replicas ["cluster.listen-address" "cluster.advertise-address"];
  ownedFlags = ["config.file" "storage.path" "web.route-prefix"] ++ lib.optional (!replicas) "cluster.listen-address";
  repeated = lib.filter (flag: let
    occurrences = lib.count (argument: builtins.match "--${lib.escapeRegex flag}(=.*)?" argument != null) config.process.argv;
  in
    occurrences
    > (
      if lib.elem flag runtimeFlags
      then 0
      else 1
    )) (ownedFlags ++ runtimeFlags);
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${instance}";};})
  ];

  options.idr.alertmanager = {
    package = mkOption {
      type = types.package;
      default = pkgs.prometheus-alertmanager;
      defaultText = lib.literalExpression "pkgs.prometheus-alertmanager";
      description = "Alertmanager package to run, by default the one of idr's nixpkgs. Its `amtool` checks the configuration when the machine is built.";
    };
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 9093;
      description = "TCP port of Alertmanager's HTTP API and web interface, where the rulers send alerts, on every address of its network namespace. Mesh peers reach it at `<mesh id>.mesh` when their entry lists the port in `inbound`, as the modules of the rulers' `alertmanager` options and of Grafana's data sources do.";
    };
    replicas = {
      enable = lib.mkEnableOption "clustering Alertmanager replicas on the mesh";
      minimumMembers = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        description = "Alert if any replica sees fewer than this many gossip members, including itself. Null leaves the minimum unset.";
      };
      psk = mkOption {
        type = types.nullOr top.idr-lib.types.secret;
        default = null;
        description = "WireGuard preshared key for gossip between replicas. Supply the same secret on every replica when replicas are enabled.";
      };
    };
    settings = mkOption {
      type = types.submodule {freeformType = types.attrsOf json;};
      default = {};
      example = lib.literalExpression ''
        {
          route.receiver = "ops";
          receivers = [{
            name = "ops";
            webhook_configs = [{url_file = {sopsFile = ./alerting.enc.json; key = "ops_webhook";};}];
          }];
        }
      '';
      description = ''
        Alertmanager's configuration, in its own format. A secret, as a
        secret reference or a SOPS source, can be the value of a field whose
        name ends in `_file`, such as `url_file` of a webhook or
        `password_file` of `basic_auth`, or an element of `files` of a header
        in `http_config.http_headers`, and nowhere else: Alertmanager reads
        the secret from its file on the machine. Building the machine checks
        the configuration with `amtool check-config`. Lists concatenate. A
        null setting is left out.
      '';
    };
  };

  config = {
    assertions =
      [
        {
          assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
          message = "Alertmanager service ${unit} needs a private network namespace. Set idr.mesh.id or use idr.network.join outside the mesh.";
        }
        {
          assertion = !cfg.replicas.enable || mesh.enable;
          message = "idr.alertmanager.replicas on ${unit} needs the mesh for gossip.";
        }
        {
          assertion = misplaced == [];
          message = "idr.alertmanager.settings of service ${unit} has secrets at ${lib.concatStringsSep ", " misplaced}: Alertmanager takes a secret only as a file, in a field whose name ends in `_file`, such as `url_file` in place of `url`, or in `http_headers.<name>.files` in place of `secrets`.";
        }
        {
          assertion = repeated == [];
          message = "process.argv of service ${unit} gives ${lib.concatMapStringsSep ", " (flag: "--${flag}") repeated} a second time: idr sets them, and Alertmanager does not start with a flag given twice.";
        }
      ]
      ++ lib.optionals replicas [
        {
          assertion = cfg.replicas.psk != null;
          message = "idr.alertmanager.replicas on ${unit} needs a psk shared by all replicas.";
        }
        {
          assertion = cfg.port != gossipPort;
          message = "idr.alertmanager.port on ${unit} cannot be ${toString gossipPort} with replicas enabled: the gossip listener uses that port.";
        }
        {
          assertion = !mesh.singleton.enable;
          message = "idr.alertmanager.replicas on ${unit} cannot run as a mesh singleton.";
        }
      ];

    idr.secrets-used = secrets ++ lib.optional (replicas && cfg.replicas.psk != null) cfg.replicas.psk;
    # Alertmanager reads a secret's file for each notification, or, for a few
    # receivers, when it loads its configuration: a reload suffices.
    idr.secrets-reloads = lib.unique (map (secret: secret.reloadTarget) secrets);

    # At a stable path, which a reload reads again.
    configData."alertmanager.json".source = configuration;

    process.argv =
      lib.optionals replicas [startReplica (lib.getExe' pkgs.iproute2 "ip") (toString gossipPort)]
      ++ [
        alertmanager
        "--config.file=${config.configData."alertmanager.json".path}"
        "--storage.path=${state}"
        "--web.listen-address=[::]:${toString cfg.port}"
        # The API stays at the root, where the rulers, Grafana and the health
        # check reach it, also when --web.external-url has a path.
        "--web.route-prefix=/"
      ]
      # Alertmanager refreshes this name after startup, when mesh DNS can
      # first publish peers that passed the readiness check.
      ++ [
        (
          if replicas
          then "--cluster.peer=${gossipPeer}"
          else "--cluster.listen-address="
        )
      ];
    # A signal could not fail the deployment that brings a configuration
    # that Alertmanager refuses.
    process.reloadCommand = top.idr-lib.reloadHttp pkgs "Alertmanager" "${http}/-/reload";

    systemd.service = {
      description = "Alertmanager ${unit}";
      # A deployment that changes only the configuration reloads Alertmanager,
      # which keeps the alerts it holds.
      reloadTriggers = [configuration];
      serviceConfig = {
        # Started once Alertmanager answers; failed once it has gone.
        Type = "exec";
        ExecStartPost = top.idr-lib.waitForHttp pkgs "Alertmanager" "${http}/-/ready";
        User = instance;
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        WorkingDirectory = state;
        SupplementaryGroups = lib.unique (map (secret: secret.group) secrets);
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"] ++ lib.optional replicas "AF_NETLINK";
      };
    };

    idr.mesh.peers = lib.mkIf replicas {
      ${mesh.id} = {
        inherit (cfg.replicas) psk;
        inbound = lib.genAttrs ["tcp" "udp"] (proto: {
          inherit proto;
          port = gossipPort;
        });
      };
    };
    idr.network.restartOnAddressChange = lib.mkDefault replicas;
    idr.mesh.rolling.enable = lib.mkIf replicas (lib.mkDefault true);

    # Peers send alerts to ready instances only.
    idr.mesh.healthChecks = lib.mkIf mesh.enable {
      ready.http = {
        inherit (cfg) port;
        path = "/-/ready";
      };
    };

    idr.telemetry.alerts.idr-alertmanager.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    idr.telemetry.metrics.alertmanager = {
      format = "prometheus";
      tcp.port = cfg.port;
    };
  };
}
