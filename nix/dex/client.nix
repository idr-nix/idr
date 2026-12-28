{
  top,
  name,
  issuer,
  client,
}: {
  config,
  lib,
  ...
}: let
  secretName = "dex-${name}";
in {
  _class = "service";
  key = "${toString ./client.nix}#${issuer}#${name}";
  imports = [
    {
      _class = "service";
      key = "${toString ./client.nix}#options";
      options.idr.dex-client = let
        read = type: description:
          lib.mkOption {
            inherit type description;
            readOnly = true;
          };
      in
        lib.mkOption {
          default = {};
          description = "OpenID Connect clients supplied by the imported modules of Dex.";
          type = lib.types.attrsOf (lib.types.submodule {
            options = {
              issuer = read lib.types.str "Dex's issuer URL, for discovery and token validation.";
              clientID = read lib.types.str "Active client ID, which is also the audience of the tokens.";
              clientSecret = read top.idr-lib.types.secret "Secret of the active client ID.";
            };
          });
        };
    }
  ];

  config = {
    assertions = [
      {
        assertion = client.secret ? source;
        message = "idr.dex.clients.${name}.module needs a secret that carries its source, as the secrets of idr.secrets do: the application's machine provides it too.";
      }
    ];
    idr.secrets.${secretName} = top.idr-lib.secretSourceOf client.secret;
    idr.dex-client.${name} = {
      inherit issuer;
      clientID = client.activeId;
      clientSecret = config.idr.secrets.${secretName};
    };
  };
}
