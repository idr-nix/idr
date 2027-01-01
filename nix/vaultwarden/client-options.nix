# The server that a reconciler talks to, and the account it signs in with.
top: {
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
in {
  _class = "service";
  key = toString ./client-options.nix;

  options.idr.vaultwarden = {
    server = mkOption {
      type = types.submodule {
        options = {
          url = mkOption {
            type = types.strMatching "https://[^/@?#[:space:]]+(/[a-zA-Z0-9._~-]+)*";
            example = "https://vault.example.com";
            description = "Public URL of the server. The Bitwarden CLI accepts only HTTPS.";
          };
          verifiesAddresses = mkOption {
            type = types.bool;
            default = false;
            description = "Whether only a sign-in provider can give an account on this server its address. A server of this repository tells in its `idr.vaultwarden.client`. For another server you vouch for it.";
          };
          caBundle = mkOption {
            type = types.path;
            default = "/etc/ssl/certs/ca-certificates.crt";
            description = "CA certificates to trust the server's certificate by.";
          };
        };
      };
      example = lib.literalExpression ''top.self.nixosConfigurations.vault-1.config.system.services."vault-''${top.self.idr.meta.roles.vault.id}".idr.vaultwarden.client'';
      description = "Vaultwarden server to work with.";
    };
    account = {
      id = mkOption {
        type = types.strMatching "[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}";
        description = "ID of the account, which the `client_id` of its API key has after `user.`.";
      };
      clientSecret = mkOption {
        type = top.idr-lib.types.secret;
        description = "The `client_secret` of the account's API key.";
      };
      masterPassword = mkOption {
        type = top.idr-lib.types.secret;
        description = "Master password of the account, which opens its vault.";
      };
    };
    interval = mkOption {
      type = types.ints.positive;
      default = 300;
      description = "Seconds between checks for drift. Failed checks retry with backoff up to this interval.";
    };
    cli = lib.mkPackageOption pkgs "bitwarden-cli" {};
  };
}
