top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkIf mkOption types;
  inherit (top.idr-lib) isSecret;
  inherit (config.idr) mesh listmonk;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  name = "listmonk-settings";
  runtime = "/run/listmonk-${unit}";
  json =
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    }).json;
  # On an unrelated dashboard edit listmonk restores masked passwords
  # from the first entry with the same UUID, even when that UUID is empty.
  accounts = ["smtp" "bounce.mailboxes" "messengers"];
  withUUID = key: index: entry: let
    id = top.idr-lib.shortHash 32 (builtins.toJSON (top.idr-lib.mapSettingsSecrets (_: "secret") [key index entry]));
  in
    entry
    // lib.optionalAttrs ((entry.uuid or "") == "") {
      uuid = lib.concatStringsSep "-" (builtins.match "(.{8})(.{4})(.{4})(.{4})(.{12})" id);
    };
  settings = lib.mapAttrs (key: value:
    if lib.elem key accounts && lib.isList value && lib.length value > 1
    then lib.imap0 (withUUID key) value
    else value)
  (lib.filterAttrs (_: v: v != null) listmonk.settings);
  rendered = top.idr-lib.secretSettings {inherit pkgs name settings;};
  oidc = settings."security.oidc" or {};
  # listmonk's JSON decoder also accepts case-insensitive field names.
  passwordsIn = parent: value:
    if lib.isList value
    then lib.concatMap (passwordsIn parent) value
    else if lib.isAttrs value && !isSecret value && !(value ? outPath)
    then
      lib.concatMap (key: let
        field = lib.toLower key;
      in
        if
          lib.elem field ["password" "client_secret" "shared_secret" "secret" "upload.s3.aws_secret_access_key" "bounce.sendgrid_key"]
          || (field == "key" && lib.elem parent ["bounce.forwardemail" "bounce.lettermint"])
        then [value.${key}]
        else passwordsIn field value.${key}) (lib.attrNames value)
    else [];
  passwords = passwordsIn "" settings;
  smtp = lib.filter (server: server.enabled or false) (lib.toList (settings.smtp or []));
  apply = pkgs.writers.writeNu "listmonk-settings" (builtins.readFile ./postgres.nu + builtins.readFile ./settings.nu);
  plan = pkgs.writeTextFile {
    name = "${name}.json";
    text = builtins.toJSON {
      inherit runtime;
      psql = lib.getExe' pkgs.postgresql "psql";
      render = lib.optionals (settings != {}) (lib.splitString " " (rendered.render "${runtime}/settings.json"));
      check = lib.optionals mesh.singleton.enable (lib.init mesh.declarations.${name}.check ++ ["${runtime}/loaded-settings.json"]);
      inputs = map (entry: lib.head (lib.splitString ":" entry)) rendered.credentials;
    };
    checkPhase = lib.optionalString (settings != {} && listmonk.package ? src && pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''
      ${apply} validate ${listmonk.package.src}/schema.sql ${rendered.placeholders}
    '';
  };
in {
  _class = "service";
  key = toString ./settings.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "Coordinate listmonk ${unit}'s single credentials with their providers before retiring the previous logins." passwords)
  ];

  options.idr.listmonk = {
    settings = mkOption {
      type = types.lazyAttrsOf json;
      default = {};
      description = ''
        Dashboard settings with listmonk's dotted keys, such as `"app.root_url"`,
        `"security.oidc"` and `smtp`. Each key manages its entire JSON value
        in PostgreSQL. Omitting a key leaves its stored value unchanged. Use
        secret references for credentials, including inside arrays.
      '';
    };
    applySettings = mkOption {
      type = types.listOf types.str;
      internal = true;
      readOnly = true;
      description = "Command for the launcher to apply listmonk's database settings.";
    };
  };
  config = {
    assertions = [
      {
        assertion = !mesh.singleton.enable || settings == {} || mesh.reloadOnShared;
        message = "Keep idr.mesh.reloadOnShared enabled so listmonk ${unit} applies settings when the mesh accepts them.";
      }
      {
        assertion = lib.all (s: s == null || s == "" || isSecret s) passwords;
        message = "Use secret references for listmonk ${unit}'s application passwords and provider secrets.";
      }
      {
        assertion = lib.all (key: let
          rows = settings.${key} or [];
        in
          lib.isList rows && lib.allUnique (map (row: row.uuid or "") rows))
        accounts;
        message = "Use a list of entries with distinct UUIDs for listmonk ${unit}'s smtp, bounce.mailboxes and messengers, or omit the UUIDs.";
      }
      {
        assertion =
          !(settings ? smtp)
          || (lib.isList settings.smtp
            && smtp != []
            && lib.all (server:
              lib.isString (server.host or null)
              && server.host != ""
              && server.host == top.idr-lib.normalizeHost server.host
              && (types.ints.between 1 65535).check (server.port or null)
              && types.ints.positive.check (server.max_conns or null)
              && lib.elem (server.auth_protocol or "") ["" "none" "cram" "plain" "login"]
              && lib.elem (server.tls_type or "none") ["none" "TLS" "STARTTLS"])
            smtp);
        message = "Give listmonk ${unit} an enabled SMTP server with host (bracket IPv6), port, positive max_conns and supported auth_protocol and tls_type.";
      }
      {
        assertion = !(oidc.enabled or false) || (lib.all (key: types.nonEmptyStr.check (oidc.${key} or null)) ["provider_url" "client_id"] && isSecret (oidc.client_secret or null));
        message = "Set provider_url, client_id and a client_secret reference for listmonk ${unit}'s OIDC login.";
      }
      {
        assertion = !(oidc.auto_create_users or false) || types.ints.positive.check (oidc.default_user_role_id or null);
        message = "Set default_user_role_id when enabling listmonk ${unit}'s OIDC auto_create_users.";
      }
    ];
    idr.listmonk.applySettings = [(toString apply) config.configData."listmonk-settings.json".path];
    idr.secrets-used = rendered.secrets;
    idr.secrets-restarts = rendered.restartTargets;
    idr.mesh.declarations = mkIf mesh.singleton.enable {
      ${name} = {
        file = rendered.placeholders;
        inherit (rendered) secrets;
      };
    };
    configData."listmonk-settings.json".source = plan;
    systemd.service = {
      reloadTriggers = [plan];
      serviceConfig.LoadCredential = rendered.credentials;
    };
  };
}
