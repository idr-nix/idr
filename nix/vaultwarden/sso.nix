top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (config.idr) mesh network;
  inherit (top.idr-lib) isSecret portsOverlap;
  cfg = config.idr.vaultwarden;
  inherit (cfg) settings;
  unit = config.systemd.unitName;
  gateways = map (name: config.idr.envoy.gateways.${name}.id) (cfg.ingress.gateways ++ cfg.ingress.adminGateways);
  scopes = lib.filter (scope: scope != "") (lib.splitString " " settings.SSO_SCOPES);

  opens = lib.any (portsOverlap {
    proto = "tcp";
    inherit (cfg) port;
  });
  onlyGateways =
    gateways
    != []
    && network.join == null
    && mesh.firewall.input == ""
    && lib.all (id: lib.elem id gateways || !opens mesh.peers.${id}.activeInbound) (lib.attrNames mesh.peers)
    && lib.all (link: link.firewall.input == "") (lib.attrValues network.links)
    && !lib.any opens (lib.attrValues network.localInbound)
    && !opens network.published
    && !lib.any (proxy: lib.hasSuffix ":${toString cfg.port}" proxy.target) network.proxyTargets;

  flag = default: description:
    mkOption {
      type = types.bool;
      inherit default description;
    };
  text = value: lib.isString value && value != "";
in {
  _class = "service";
  key = toString ./sso.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "An OIDC client has one secret. Register a second client for Vaultwarden ${unit} before retiring the first."
      [settings.SSO_CLIENT_SECRET or null])
  ];

  options.idr.vaultwarden = {
    settings = mkOption {
      type = types.submodule ({config, ...}: {
        options = {
          SSO_ENABLED = flag false "Sign in through the OpenID Connect provider in SSO_AUTHORITY, SSO_CLIENT_ID and SSO_CLIENT_SECRET.";
          SSO_ONLY =
            flag config.SSO_ENABLED "Refuse to sign in with an e-mail address and the master password. The gateways then refuse to register accounts without the provider."
            // {defaultText = lib.literalMD "the value of `SSO_ENABLED`";};
          SSO_SIGNUPS_MATCH_EMAIL = flag false "Connect a person from the provider to an existing account with the same address, whoever registered it.";
          SSO_ALLOW_UNKNOWN_EMAIL_VERIFICATION = flag false "Accept addresses that the provider does not call verified.";
          EMAIL_CHANGE_ALLOWED =
            flag (!config.SSO_ENABLED) "Let people change the address of their account. Without mail Vaultwarden asks for no proof that the new one is theirs."
            // {defaultText = lib.literalMD "false with `SSO_ENABLED`, otherwise true";};
          SSO_SCOPES = mkOption {
            type = types.str;
            default = "email profile offline_access";
            description = ''
              Scopes to request besides openid, separated by spaces. With
              offline_access the provider decides how long a session lasts.
            '';
          };
        };
      });
    };
    oidc.autheliaClient = mkOption {
      type = types.nullOr types.attrs;
      readOnly = true;
      default =
        if settings.SSO_ENABLED
        then {
          client_id = settings.SSO_CLIENT_ID;
          redirect_uris = ["${cfg.client.url}/identity/connect/oidc-signin"];
          scopes = lib.unique (["openid"] ++ scopes);
          response_types = ["code"];
          grant_types = ["authorization_code"] ++ lib.optional (lib.elem "offline_access" scopes) "refresh_token";
          require_pkce = true;
          pkce_challenge_method = "S256";
          token_endpoint_auth_method = "client_secret_basic";
        }
        else null;
      defaultText = lib.literalMD "The registration derived from `domain` and `settings`, or null without `SSO_ENABLED`.";
      description = "Authelia client settings. Add the secret's digest and the authorization policy at the issuer.";
    };
    client = mkOption {
      type = types.submodule {
        options = {
          url = mkOption {
            type = types.str;
            readOnly = true;
            default = lib.removeSuffix "/" cfg.domain;
            defaultText = lib.literalMD "`domain` without a trailing slash";
            description = "Public URL of the server.";
          };
          verifiesAddresses = mkOption {
            type = types.bool;
            readOnly = true;
            default =
              settings.SSO_ENABLED
              && settings.SSO_ONLY
              && !settings.SSO_SIGNUPS_MATCH_EMAIL
              && !settings.SSO_ALLOW_UNKNOWN_EMAIL_VERIFICATION
              && !settings.EMAIL_CHANGE_ALLOWED
              && !settings.SIGNUPS_ALLOWED
              && lib.hasPrefix "${cfg.runtimeDirectory}/" (toString settings.CONFIG_FILE)
              && onlyGateways;
            defaultText = lib.literalMD "derived from `settings`, the gateways and the ports that the service opens";
            description = ''
              Whether only the sign-in provider can give an account its
              address, so that others may rely on it. This needs the defaults
              that `SSO_ENABLED` sets, a `CONFIG_FILE` that does not outlive
              the process, and a server that only the gateways of
              `idr.vaultwarden.ingress` can reach: the server registers an
              invited address for anybody who asks it directly. Any other
              mesh peer, linked namespace, published port or proxy that the
              service grants its HTTP port makes this false, as do firewall
              rules of its own and a joined namespace.

              You vouch for what the service cannot see. These are programs
              placed in its network namespace, routes to it that an ingress
              declares itself, settings changed on the admin page of the
              running server, and accounts registered before the provider was
              the only way in.
            '';
          };
        };
      };
      default = {};
      readOnly = true;
      description = "What clients of this server need to know about it.";
    };
  };

  config.assertions = [
    {
      assertion = !settings.SSO_ENABLED || (text (settings.SSO_AUTHORITY or null) && text (settings.SSO_CLIENT_ID or null) && isSecret (settings.SSO_CLIENT_SECRET or null));
      message = "Set SSO_AUTHORITY, SSO_CLIENT_ID and a secret SSO_CLIENT_SECRET in idr.vaultwarden.settings of ${unit} for SSO_ENABLED.";
    }
  ];
}
