top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkIf types;
  inherit (config.idr) mesh;
  inherit (config.idr.goalert) settings credentials package;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  name = "goalert-settings";
  runtime = "${name}-${unit}";
  file = "/run/${runtime}/settings.json";
  rendered = top.idr-lib.secretSettings {inherit pkgs name settings;};
  targets = lib.unique (rendered.restartTargets ++ map (s: s.restartTarget) (lib.attrValues credentials));
  proposal = lib.optional mesh.singleton.enable "idr-mesh-declare@${unit}.service";
  plan = pkgs.writers.writeJSON "${name}.json" {
    inherit file;
    binary = lib.getExe package;
    environment = lib.attrNames credentials;
    check = lib.optionals mesh.singleton.enable (lib.init mesh.declarations.${name}.check ++ ["/run/${runtime}/loaded.json"]);
    inputs = map (s: lib.head (lib.splitString ":" s)) rendered.credentials;
  };
  apply = pkgs.writers.writeNu name (builtins.readFile ./settings.nu);
  text = types.either types.str top.idr-lib.types.settingsSecret;
  oidc = settings.OIDC or {};
  # Go's JSON decoder also accepts case-insensitive spellings of these fields.
  protected = lib.concatMap (group:
    lib.attrValues (lib.filterAttrs (key: _:
      lib.elem (lib.toLower key) [
        "clientsecret"
        "apikey"
        "accesstoken"
        "signingsecret"
        "authtoken"
        "alternateauthtoken"
        "password"
      ])
    group))
  (lib.attrValues settings);
in {
  _class = "service";
  key = toString ./settings.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "GoAlert ${unit}'s provider credentials require coordinated replacement with the provider." protected)
  ];

  options.idr.goalert.settings = lib.mkOption {
    type = types.attrsOf (types.attrsOf (types.oneOf [types.bool types.int text (types.listOf text)]));
    default = {};
    description = ''
      GoAlert admin settings in the nested JSON format of `goalert set-config`.
      Use the upstream field names and secret references for credentials.
      A deployment updates the declared fields in PostgreSQL, preserving omitted
      settings. GoAlert receives a change notification without restarting.
    '';
  };

  config = lib.mkMerge [
    # Publish an empty declaration as well, so a returning candidate
    # cannot restore settings after their declaration has been withdrawn.
    (mkIf mesh.singleton.enable {
      idr.mesh.declarations.${name} = {
        file = rendered.placeholders;
        inherit (rendered) secrets;
      };
    })

    (mkIf (settings != {}) {
      assertions = [
        {
          assertion = lib.all (s: top.idr-lib.isSecret s || s == "") protected;
          message = "Give GoAlert ${unit} provider passwords, client secrets, tokens and API keys as runtime secrets.";
        }
        {
          assertion = !(oidc.Enable or false) || lib.all (key: oidc ? ${key} && oidc.${key} != "") ["IssuerURL" "ClientID" "ClientSecret"];
          message = "Set OIDC.IssuerURL, ClientID and ClientSecret to enable OIDC on GoAlert ${unit}.";
        }
      ];
      idr.secrets-used = rendered.secrets;
      idr.secrets-restarts-units.settings = targets;
      idr.mesh.units = lib.optional mesh.enable "settings";
      idr.network.units = lib.optional (!mesh.enable) "settings";
      systemd.services.settings = {
        description = "Apply GoAlert admin settings for ${unit}";
        environment = config.idr.goalert.databaseEnvironment;
        wantedBy = lib.optional (!mesh.enable) "${unit}.service";
        wants = targets ++ proposal;
        after = ["${unit}.service"] ++ targets ++ proposal;
        partOf = ["${unit}.service"];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          Restart = "on-failure";
          RestartSec = 10;
          DynamicUser = true;
          RuntimeDirectory = runtime;
          RuntimeDirectoryMode = "0700";
          UMask = "0077";
          LoadCredential = rendered.credentials ++ lib.mapAttrsToList (key: s: "${key}:${s.path}") credentials;
          ExecStartPre = rendered.render file;
          ExecStart = "${apply} ${plan}";
        };
      };
    })
  ];
}
