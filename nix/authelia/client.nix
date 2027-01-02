top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  credential = import ./credential.nix;
  # Resolve the CLI on the operator's machine, not on the client's.
  script = lib.escapeShellArgs ["nix" "shell" "path:${top.inputs.nixpkgs}#authelia" "--command" "nu" "-n" "-c" credential.generate];
in {
  _class = "service";
  key = toString ./client.nix;

  options.idr.authelia-client = mkOption {
    default = {};
    description = "OIDC credentials generated in the client role. Give only the digest to Authelia.";
    type = types.attrsOf (types.submodule ({
      name,
      config,
      ...
    }: {
      options = {
        secret = mkOption {
          type = top.idr-lib.types.secret;
          description = "Client secret generated once with idr-rotate-keys. Set sopsFile to a JSON SOPS file in the client role. The field defaults to this entry's name.";
        };
        digest = mkOption {
          type = top.idr-lib.types.secretSource;
          readOnly = true;
          description = "Source for Authelia's client_secret. The PBKDF2 verifier is public in the repository and Nix store.";
        };
      };
      config = {
        secret = let
          generate = {
            public = true;
            inherit script;
          };
        in {
          key = lib.mkDefault name;
          format = "json";
          rotate = null;
          inherit generate;
          # The script asks no provider.
          lab = {inherit generate;};
        };
        digest.template = let
          value = config.secret.publicKey;
        in
          assert lib.assertMsg (lib.isString value && builtins.match credential.digest value != null) "Generate the OIDC credential for ${name} with idr-rotate-keys before using its digest."; value;
      };
    }));
  };

  config.idr.secrets-used = map (client: client.secret) (lib.attrValues config.idr.authelia-client);
}
