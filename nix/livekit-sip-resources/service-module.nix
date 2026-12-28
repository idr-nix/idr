top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isSecret;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  packages = top.self.packages.${system};
  controller = lib.getExe packages.idr-livekit-sip-resources;
  prepare = lib.getExe packages.idr-livekit-sip-prepare;
  cfg = config.idr.livekit-sip.resources;
  mesh = config.idr.mesh;
  unit = config.systemd.unitName;
  controllerId =
    if mesh.enable
    then mesh.id
    else "local-${unit}";
  runtime = "idr-livekit-sip-resources-${unit}";
  directory = "/run/${runtime}";
  loaded = "${directory}/loaded.json";
  desired = "${directory}/desired.json";
  metrics = "${directory}/resources.prom";
  lease = "livekit-sip-resources";
  registry = "livekit-sip-ids";
  check = mesh.declarations.${lease}.check;

  json =
    (top.idr-lib.types.jsonMergedBy {
      description = "LiveKit SIP API settings";
      atomTypes = [top.idr-lib.types.settingsSecret];
      key = _: null;
    }).json;
  resources = description:
    mkOption {
      inherit description;
      type = types.attrsOf (types.attrsOf json);
      default = {};
    };
  named = name: obj: {inherit name;} // obj;
  payload = {
    inboundTrunks = lib.mapAttrs named cfg.inboundTrunks;
    outboundTrunks = lib.mapAttrs named cfg.outboundTrunks;
    dispatchRules = lib.mapAttrs (name: rule: named name (removeAttrs rule ["trunks"]) // {trunk_ids = rule.trunks or [];}) cfg.dispatchRules;
  };
  reserved = ["sip_trunk_id" "sipTrunkId" "sip_dispatch_rule_id" "sipDispatchRuleId" "trunk_ids" "trunkIds" "created_at" "createdAt" "updated_at" "updatedAt"];
  validGroup = group: let
    names = lib.mapAttrsToList (name: entry: entry.name or name) group;
  in
    lib.all (name: builtins.match "[a-zA-Z0-9_.-]+" name != null) (lib.attrNames group)
    && lib.all (name: lib.isString name && name != "") names
    && lib.allUnique names
    && lib.all (entry: !lib.any (field: entry ? ${field}) reserved) (lib.attrValues group);
  secretOrEmpty = value: value == null || value == "" || isSecret value;
  rendered = top.idr-lib.secretSettings {
    inherit pkgs;
    name = "livekit-sip-resources";
    settings = payload;
  };
  # Secret paths include the local unit name. Seal the same positions and
  # contents on all replicas, even when a credential is used more than once.
  declaration = pkgs.writeText "livekit-sip-declaration.json" (builtins.toJSON {
    version = 1;
    inherit (cfg) url prune;
    resources =
      top.idr-lib.mapSettingsSecrets (secret: {
        "@credential@" = lib.lists.findFirstIndex (s: s.path == secret.path) null rendered.secrets;
      })
      payload;
  });
  ready = pkgs.runCommand "livekit-sip-resources-verified" {} ''
    ${prepare} ${rendered.placeholders}
    touch "$out"
  '';
  settings = pkgs.writeText "livekit-sip-controller.json" (builtins.toJSON {
    version = 1;
    inherit (cfg) url prune interval;
    inherit desired;
    controller = controllerId;
    registry =
      if mesh.enable
      then "/run/idr-mesh/shared/${mesh.id}/${registry}.json"
      else "/var/lib/${runtime}/${registry}.json";
    mesh =
      if mesh.enable
      then {
        proposal = "${mesh.sharedDirectory}/proposals/${registry}.json";
        lease = "/run/idr-mesh/leases/${lease}.json";
        check = lib.init check ++ [loaded];
      }
      else null;
    metrics =
      if config.idr.telemetry.collecting
      then metrics
      else null;
  });
  credentials = map (item: "%d/" + lib.head (lib.splitString ":" item)) rendered.credentials;
  used = [cfg.apiSecret] ++ lib.optional (isSecret cfg.apiKey) cfg.apiKey ++ rendered.secrets;
  own = ''source=${builtins.toJSON unit},endpoint="files"'';
  successes = ''idr_livekit_sip_resources_last_success_timestamp_seconds{controller=${builtins.toJSON controllerId},endpoint="files"}'';
  lastSuccess =
    if mesh.enable
    then "max(${successes})"
    else successes;
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = lib.mkIf (!mesh.enable) "/var/lib/private/${runtime}";};})
  ];

  options.idr.livekit-sip.resources = {
    url = mkOption {
      type = types.strMatching "https?://[^/@?#[:space:]]+";
      example = "http://aaaaaaaaaaaa.mesh:7880";
      description = "LiveKit server API URL. All replicas of this controller manage one cluster at this URL.";
    };
    apiKey = mkOption {
      type = types.either types.nonEmptyStr top.idr-lib.types.secret;
      description = "LiveKit API key ID, or the runtime file of the selected key ID.";
    };
    apiSecret = mkOption {
      type = top.idr-lib.types.secret;
      description = "LiveKit secret for signing SIP admin requests.";
    };
    inboundTrunks = resources "Inbound trunks by local name. Each value is a LiveKit SIPInboundTrunkInfo with the name defaulting to the attribute name.";
    outboundTrunks = resources "Outbound trunks by local name. Each value is a LiveKit SIPOutboundTrunkInfo with the name defaulting to the attribute name.";
    dispatchRules = resources ''
      Dispatch rules by local name. Set `trunks` to the names of the inbound
      trunks the rule serves, in place of LiveKit's generated `trunk_ids`.
      Other fields follow SIPDispatchRuleInfo.
    '';
    prune = mkOption {
      type = types.bool;
      default = false;
      description = "Delete this controller's previously created resources after removal from the declaration. A trunk with references is retained.";
    };
    interval = mkOption {
      type = types.ints.positive;
      default = 300;
      description = "Seconds between checks for drift by the active controller.";
    };
  };

  config = {
    assertions = [
      {
        assertion = mesh.enable || (config.idr.dataDirs.default.path or null) != null;
        message = "Set idr.dataDirs.default.path on ${unit} to preserve the LiveKit SIP ownership ledger outside the mesh.";
      }
      {
        assertion = lib.all validGroup [cfg.inboundTrunks cfg.outboundTrunks cfg.dispatchRules];
        message = "idr.livekit-sip.resources on ${unit}: use local names of letters, digits, dots, dashes and underscores, distinct nonempty names per kind and leave IDs and timestamps to LiveKit.";
      }
      {
        assertion = lib.all (rule: let
          names = rule.trunks or [];
        in
          lib.isList names && names != [] && lib.all (name: lib.isString name && cfg.inboundTrunks ? ${name}) names && lib.allUnique names) (lib.attrValues cfg.dispatchRules);
        message = "idr.livekit-sip.resources.dispatchRules on ${unit}: each rule needs trunks listing distinct declared inbound trunk names.";
      }
      {
        assertion =
          lib.all (trunk: secretOrEmpty (trunk.auth_password or (trunk.authPassword or null))) (lib.attrValues cfg.inboundTrunks ++ lib.attrValues cfg.outboundTrunks)
          && lib.all (entry: lib.all (rule: secretOrEmpty (rule.pin or null)) (lib.attrValues (entry.rule or {}))) (lib.attrValues cfg.dispatchRules);
        message = "idr.livekit-sip.resources on ${unit}: supply passwords and PINs as secrets.";
      }
    ];

    idr.mesh = lib.mkIf mesh.enable {
      shared = [registry];
      declarations.${lease} = {
        inherit lease;
        file = declaration;
        secrets = rendered.secrets;
      };
    };
    idr.secrets-used = used;
    idr.secrets-restarts = map (secret: secret.restartTarget) used;
    process.argv = [controller settings];
    systemd.service = {
      description = "Reconcile LiveKit SIP trunks and dispatch rules for ${unit}";
      restartTriggers = lib.optional (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ready;
      serviceConfig = {
        # Only root can publish the ownership ledger through mesh proposals.
        DynamicUser = !mesh.enable;
        ReadWritePaths = lib.mkIf mesh.enable ["/var/lib/idr-mesh"];
        StateDirectory = lib.mkIf (!mesh.enable) runtime;
        StateDirectoryMode = lib.mkIf (!mesh.enable) "0700";
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0700";
        UMask = "0077";
        LoadCredential =
          rendered.credentials
          ++ [
            "api-key:${
              if isSecret cfg.apiKey
              then cfg.apiKey.path
              else pkgs.writeText "livekit-api-key" cfg.apiKey
            }"
            "api-secret:${cfg.apiSecret.path}"
          ];
        ExecStartPre =
          [
            (rendered.render "${directory}/input.json")
            "${prepare} ${directory}/input.json ${desired}"
          ]
          ++ lib.optional mesh.enable (lib.escapeShellArgs ([(lib.head check) "seal" loaded declaration] ++ credentials));
        Restart = "always";
        RestartSec = "5s";
      };
    };
    idr.telemetry.metrics.livekit-sip-resources = {
      format = "prometheus";
      file = metrics;
    };
    idr.telemetry.alerts.idr-livekit-sip-resources.rules = {
      IdrLiveKitSipReconciliationFailed = {
        expr = "idr_livekit_sip_resources_failed{${own}} == 1";
        for = "2m";
        annotations.summary = "LiveKit SIP resource reconciliation failed for {{ $labels.source }} on {{ $labels.machine }}.";
      };
      IdrLiveKitSipReconciliationStalled = {
        expr = "time() - ${lastSuccess} > ${toString (3 * cfg.interval)} or absent(${successes})";
        for = "5m";
        annotations.summary = "No controller of LiveKit SIP ${controllerId} reports a recent successful pass.";
      };
      IdrLiveKitSipReconciliationSlow = {
        expr = "idr_livekit_sip_resources_duration_seconds{${own}} > 30 or rate(idr_livekit_sip_resources_cpu_seconds_total{${own}}[15m]) > 0.2";
        annotations.summary = "LiveKit SIP resource reconciliation took over 30 seconds or more than a fifth of a CPU for {{ $labels.source }} on {{ $labels.machine }}.";
      };
    };
  };
}
