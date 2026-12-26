top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  cfg = config.idr.element-web;
  unit = config.systemd.unitName;
  json = types.attrsOf (pkgs.formats.json {}).type;
  file = name: settings: pkgs.writeText "element-${name}.json" (builtins.toJSON settings);

  given = name: !lib.elem (cfg.settings.${name} or null) [null ""];
  baseUrl = cfg.settings.default_server_config."m.homeserver".base_url or null;

  # Browsers download these settings, and can read neither a secret nor a
  # file of the machine.
  isLocal = value:
    top.idr-lib.types.settingsSecret.check value
    || lib.isPath value
    || lib.isDerivation value
    || (lib.isString value && lib.any (directory: lib.hasPrefix "${directory}/" value) [builtins.storeDir "/run/secrets" "/run/idr-secrets"]);
  locals = loc: value:
    if isLocal value
    then [(lib.showOption loc)]
    else if lib.isAttrs value
    then lib.concatLists (lib.mapAttrsToList (name: locals (loc ++ [name])) value)
    else if lib.isList value
    then lib.concatMap (locals loc) value
    else [];
  unpublishable = lib.unique (locals ["idr" "element-web"] {inherit (cfg) settings callSettings;});
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [top.self.modules.service.nginx];

  options.idr.element-web = {
    package = mkOption {
      type = types.package;
      default = top.self.packages.${system}.element-web;
      defaultText = lib.literalExpression "inputs.idr.packages.\${system}.element-web";
      description = "Directory of the Element Web release to serve, with Element Call in `widgets/element-call`.";
    };
    settings = mkOption {
      type = json;
      default = {};
      example = {
        default_server_name = "example.org";
        disable_custom_urls = true;
        element_call.use_exclusively = true;
      };
      description = ''
        Element Web's `config.json`, which every visitor can read. Set
        `default_server_config` or `default_server_name`. The integration
        manager is off unless `integrations_ui_url` and
        `integrations_rest_url` are set.
      '';
    };
    callSettings = mkOption {
      type = json;
      default = {};
      example = {matrix_rtc_mode = "matrix_2_0";};
      description = "`config.json` of the bundled Element Call, which every visitor can read.";
    };
  };

  config = {
    assertions = [
      {
        assertion =
          if given "default_hs_url"
          then !(given "default_server_name" || given "default_server_config")
          else given "default_server_name" || !lib.elem baseUrl [null ""];
        message = "Set default_server_name or default_server_config.\"m.homeserver\".base_url in idr.element-web.settings on ${unit}, without the deprecated default_hs_url.";
      }
      {
        assertion = unpublishable == [];
        message = "Browsers read the settings of Element Web on ${unit}, so they cannot hold secrets or files of the machine: ${lib.concatStringsSep ", " unpublishable}.";
      }
    ];

    # Upstream falls back to Element's public integration manager.
    idr.element-web.settings = {
      integrations_ui_url = lib.mkDefault null;
      integrations_rest_url = lib.mkDefault null;
    };

    idr.nginx.settings.http = {
      map."$uri $element_cache_control" = {
        default = lib.mkDefault "no-cache";
        # Names that change with the content. Upstream has browsers
        # revalidate translations nevertheless.
        ${''"~^/(bundles|widgets/element-call/assets)/|^(?!/i18n/).*[./]([0-9a-f]{7}|[0-9a-f]{20})[.][0-9a-z]+$"''} = lib.mkDefault ''"public, max-age=31536000, immutable"'';
      };
      server.element = {
        root = lib.mkDefault cfg.package;
        # The port of a gateway in front differs from the listener's.
        absolute_redirect = lib.mkDefault false;
        add_header = lib.mapAttrs (_: lib.mkDefault) {
          cache = "Cache-Control $element_cache_control";
          content-security-policy = ''Content-Security-Policy "frame-ancestors 'self'" always'';
          content-type-options = "X-Content-Type-Options nosniff always";
          frame-options = "X-Frame-Options SAMEORIGIN always";
          xss-protection = ''X-XSS-Protection "1; mode=block" always'';
        };
        location = {
          "= /config.json".alias = file "web" cfg.settings;
          "= /widgets/element-call/config.json".alias = file "call" cfg.callSettings;
        };
      };
    };
  };
}
