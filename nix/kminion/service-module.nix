top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkIf mkOption types;
  inherit (top.idr-lib) isSecret;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  instance = "kminion-${unit}";
  file = "/run/${instance}/config.json";
  inherit (config.idr) kminion mesh;
  inherit (kminion) settings;
  inherit (settings.exporter) host port;
  address =
    if host == "::"
    then "::1"
    else if lib.elem host ["" "0.0.0.0" "localhost"]
    then "127.0.0.1"
    else host;
  clients = lib.attrValues config.idr.kafkaClients;
  brokers = settings.kafka.brokers or [];
  json =
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    }).json;

  # A keytab can contain arbitrary bytes. File options receive the credential
  # path, while other secrets can be substituted in the YAML itself.
  # KMinion matches configuration keys case-insensitively.
  leaves = path: value:
    if lib.isAttrs value && !(value ? outPath) && !isSecret value
    then lib.concatLists (lib.mapAttrsToList (name: leaves (path ++ [name])) value)
    else [
      {
        inherit path value;
        name = lib.toLower (lib.last path);
      }
    ];
  fields = leaves [] settings;
  files = lib.filter (item:
    isSecret item.value
    && lib.elem item.name [
      "cafilepath"
      "certfilepath"
      "keyfilepath"
      "keytabpath"
      "kerberosconfigpath"
    ])
  fields;
  rendered = top.idr-lib.secretSettings {
    inherit pkgs;
    name = instance;
    settings =
      lib.foldl' (acc: item:
        lib.recursiveUpdate acc (lib.setAttrByPath item.path "/run/credentials/${unit}.service/${item.name}"))
      settings
      files;
  };
  secrets = rendered.secrets ++ map (item: item.value) files;
  protected = lib.all ({
    name,
    value,
    ...
  }:
    !lib.elem name ["key" "passphrase" "password" "clientsecret"]
    || value == null
    || value == ""
    || isSecret value)
  fields;

  # KMinion has no validation command. Its strict decoder and validators
  # run before the Kafka client rejects the deliberately invalid seed port.
  verified = pkgs.runCommand "kminion-checked" ({
      CONFIG_FILEPATH = rendered.placeholders;
      KAFKA_BROKERS = lib.concatStringsSep "," (brokers ++ ["127.0.0.1:idr-check"]);
      KAFKA_TLS_ENABLED = "false";
    }
    // lib.optionalAttrs (settings.kafka.sasl.mechanism or null == "GSSAPI") {
      KAFKA_SASL_ENABLED = "false";
    }) ''
    if ${lib.getExe kminion.package} >log 2>&1 || ! grep -q 'unable to parse port from addr.*idr-check' log; then
      cat log >&2
      exit 1
    fi
    touch "$out"
  '';

  own = ''source=${builtins.toJSON unit},endpoint="kminion"'';
  namespace = settings.exporter.namespace or "kminion";
  prefix = lib.optionalString (namespace != "") "${namespace}_";
  up = "${prefix}exporter_up";
  lag = "${prefix}kafka_consumer_group_topic_lag";
  service = "KMinion {{ $labels.source }} on {{ $labels.machine }}";
  alerts =
    {
      IdrKMinionIncomplete = {
        expr = ''up{${own}} == 1 unless on (machine, source) ({__name__=${builtins.toJSON up},${own}} == 1)'';
        for = "3m";
        annotations.summary = "${service} answers HTTP but cannot collect all enabled Kafka metrics.";
      };
      IdrKMinionSlow = {
        expr = "scrape_duration_seconds{${own}} > 8";
        for = "5m";
        annotations.summary = "Scraping ${service} takes over eight seconds.";
      };
      IdrKMinionCpuBusy = {
        expr = "rate(process_cpu_seconds_total{${own}}[5m]) > 0.9";
        for = "10m";
        annotations.summary = "${service} uses over 90% of a CPU.";
      };
    }
    // lib.optionalAttrs (kminion.maxConsumerLag != null) {
      IdrKMinionConsumerBehind = {
        expr = ''{__name__=${builtins.toJSON lag},${own}} > ${toString kminion.maxConsumerLag}'';
        for = "10m";
        annotations.summary = "${service} reports consumer group {{ $labels.group_id }} is {{ $value }} messages behind on {{ $labels.topic_name }}.";
      };
    };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = with top.self.modules.service; [preset telemetry kafka-client];

  options.idr.kminion = {
    package = lib.mkPackageOption pkgs "kminion" {};
    maxConsumerLag = mkOption {
      type = types.nullOr types.ints.unsigned;
      default = null;
      description = "Alert above this many messages of lag per consumer group and topic. Null leaves lag alerting to the application.";
    };
    settings = mkOption {
      type = types.lazyAttrsOf json;
      default = {};
      description = ''
        KMinion YAML settings. A secret supplies a file for TLS and Kerberos
        paths and its content elsewhere. Kafka uses the sole declared Kafka
        client's bootstrap address by default. The exporter listens on
        127.0.0.1:8080 and aggregates offsets and lag by topic.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give KMinion ${unit} a mesh ID or a private network namespace.";
      }
      {
        assertion = lib.isList brokers && brokers != [] && lib.all (b: lib.isString b && b != "") brokers;
        message = "Declare one idr.kafkaClients entry for KMinion ${unit} or give settings.kafka.brokers a list of bootstrap addresses.";
      }
      {
        assertion = protected;
        message = "Use runtime secrets for KMinion ${unit}'s Kafka passwords, client secret, TLS private key and passphrase.";
      }
    ];
    idr.kminion.settings = {
      kafka = {
        brokers = mkIf (lib.length clients == 1) (mkDefault [(lib.head clients).bootstrapServers]);
        retryInitConnection = mkDefault true;
      };
      minion = {
        consumerGroups.granularity = mkDefault "topic";
        topics.granularity = mkDefault "topic";
        # Describing log directories needs a cluster-wide grant.
        logDirs.enabled = mkDefault false;
      };
      exporter = {
        host = mkDefault "127.0.0.1";
        port = mkDefault 8080;
      };
    };
    idr.mesh.healthChecks.ready.http = mkIf mesh.enable {
      host = address;
      inherit port;
      path = "/ready";
    };
    idr.telemetry = {
      metrics.kminion = {
        format = "prometheus";
        tcp = {
          inherit port;
          address = mkDefault address;
        };
      };
      alerts.idr-kminion.rules = lib.mapAttrsRecursive (_: mkDefault) alerts;
    };
    idr.secrets-used = secrets;
    idr.secrets-restarts = lib.unique (map (s: s.restartTarget) secrets);

    process.argv = [(lib.getExe kminion.package)];
    systemd.service = {
      description = "Kafka metrics and consumer lag for ${unit}";
      environment = {
        CONFIG_FILEPATH = file;
        VERSION = kminion.package.version or "unknown";
      };
      restartTriggers = lib.optional (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) verified;
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        AmbientCapabilities = lib.optional (port < 1024) "CAP_NET_BIND_SERVICE";
        RuntimeDirectory = instance;
        RuntimeDirectoryMode = "0700";
        ExecStartPre = rendered.render file;
        LoadCredential = rendered.credentials ++ map (item: "${item.name}:${item.value.path}") files;
      };
    };
  };
}
