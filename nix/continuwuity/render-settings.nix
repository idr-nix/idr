{
  top,
  lib,
  pkgs,
  unit,
  settings,
  smtpPassword,
  appservices,
}: let
  runtime = "/run/continuwuity-${unit}";
  inherit (settings) global;
  # Path-valued fields take the systemd credential directly. The other
  # secrets are inserted only when writing TOML and registration files.
  paths = lib.filter (path: lib.hasAttrByPath path global) [
    ["registration_token_file"]
    ["turn_secret_file"]
    ["tls" "key"]
    ["oauth" "oidc" "client_secret_file"]
    ["smtp" "connection_uri_file"]
    ["matrix_rtc" "livekit" "api_secret_file"]
    ["matrix_rtc" "livekit" "webhook_secret_files"]
  ];
  privatePaths =
    (lib.concatMap (path: lib.toList (lib.getAttrFromPath path global)) paths)
    ++ lib.attrValues global.appservice_registration_files;
  certs = lib.optional (global ? tls.certs) ["tls" "certs"];
  files = lib.unique (lib.filter top.idr-lib.isSecret (privatePaths ++ [(global.tls.certs or null)]));
  name = secret: "file-${top.idr-lib.shortHash 16 (toString secret.path)}";
  replace = top.idr-lib.mapSettingsSecrets (secret: "/run/credentials/${unit}.service/${name secret}");
  prepared =
    lib.updateManyAttrsByPath (map (path: {
      inherit path;
      update = replace;
    }) (paths ++ certs ++ [["appservice_registration_files"]]))
    global;
  rendered = top.idr-lib.secretSettings {
    inherit pkgs;
    name = "continuwuity";
    settings = {
      config = settings // {global = prepared;};
      registrations =
        lib.mapAttrsToList (id: registration: {
          path = global.appservice_registration_files.${id};
          inherit registration;
        })
        appservices;
      inherit smtpPassword;
    };
  };
  prepare = pkgs.writers.writeNu "continuwuity-settings" (builtins.readFile ./settings.nu);
  secrets = lib.unique (rendered.secrets ++ files);
in {
  inherit secrets;
  validPaths = lib.all (value:
    top.idr-lib.isSecret value
    || (lib.isString value && value != "" && !(lib.hasPrefix "${builtins.storeDir}/" value)))
  privatePaths;
  restartTargets = lib.unique (map (secret: secret.restartTarget) secrets);
  credentials = rendered.credentials ++ map (secret: "${name secret}:${secret.path}") files;
  commands = [
    (rendered.render "${runtime}/settings.json")
    "${prepare} ${runtime}"
  ];
}
