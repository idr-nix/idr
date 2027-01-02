top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (config.idr.ntfy) settings;
  cfg = config.idr.ntfy.webPush;
  # All candidates must declare an identical recipe. Resolve ntfy for
  # the machine running idr-rotate-keys, which may have another architecture.
  generate = ''
    exec nix shell path:${top.inputs.nixpkgs}#ntfy-sh --command nu -n -c ${lib.escapeShellArg ''
      ^ntfy webpush keys --output-file $env.out | ignore
      let pair = open --raw $env.out | from yaml
      $pair.web-push-private-key | save --raw --force $env.out
      $pair.web-push-public-key | save --raw $env.publicOut
    ''}
  '';
in {
  _class = "service";
  key = toString ./web-push.nix;

  options.idr.ntfy.webPush = mkOption {
    default = null;
    description = "Generate and keep a Web Push key pair for background browser notifications. Omit to supply ntfy's native settings.";
    type = types.nullOr (types.submodule {
      options = {
        email = mkOption {
          type = types.nonEmptyStr;
          description = "Administrator email address presented to browser push services.";
        };
        key = mkOption {
          type = top.idr-lib.types.secret;
          description = "JSON SOPS destination for the shared VAPID key pair. The field defaults to vapid.";
        };
      };
      config.key = let
        pair = {
          public = true;
          script = generate;
        };
      in {
        key = lib.mkDefault "vapid";
        format = "json";
        rotate = null;
        generate = pair;
        # The script asks no provider.
        lab.generate = pair;
      };
    });
  };

  config = lib.mkIf (cfg != null) {
    assertions = [
      {
        assertion = lib.isString (settings.base-url or null) && settings.base-url != "";
        message = "Set idr.ntfy.settings.base-url to the server's web address for Web Push.";
      }
    ];
    idr.ntfy.settings = {
      # The generation plan must evaluate before the public field exists.
      web-push-public-key = top.idr-lib.secretFrom "svc-${config.systemd.unitName}--ntfy-vapid-public" {publicKeyOf = cfg.key;};
      web-push-private-key = cfg.key;
      web-push-email-address = cfg.email;
    };
  };
}
