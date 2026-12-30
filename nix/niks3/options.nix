{
  flags,
  idr-lib,
  lib,
  oidc,
  pkgs,
}: let
  inherit (lib) mkOption types;
  address = scheme: types.nullOr (types.strMatching "${scheme}://[^/?#@[:space:]]+(/[^?#[:space:]]*)?");
in {
  package = mkOption {
    type = types.package;
    default = pkgs.niks3;
    defaultText = lib.literalExpression "pkgs.niks3";
    description = "The niks3 package, with `niks3-server` and `niks3`.";
  };
  port = mkOption {
    type = types.ints.between 1 65535;
    default = 5751;
    description = "Port on which the server listens in its workload.";
  };
  public = mkOption {
    type = types.bool;
    default = false;
    description = ''
      Whether the read proxy serves everyone who reaches the cache. niks3
      asks every reader for a token once a rule of `oidc` grants `read`, or
      `settings.mtls-bound-subject-read` names a subject. Evaluation refuses a
      configuration in which that differs from this option.
    '';
  };
  databasePassword = mkOption {
    type = types.nullOr idr-lib.types.secret;
    default = null;
    description = ''
      Password of the database user, for a connection string in
      `settings.db` that leaves it out. The server gets it as a PostgreSQL
      password file.
    '';
  };
  signingKeys = mkOption {
    type = types.attrsOf idr-lib.types.secret;
    default = {};
    example = lib.literalExpression ''{cache = config.idr.secrets.cache-signing-key;}'';
    description = ''
      Keys to add to `settings.sign-key-path`. With `generate.nixSigningKey`
      each generation has its own name and the attribute is a local label.
      For a manual key use its Nix key name as the attribute and put the
      part after the colon of `nix key generate-secret` in the secret.
    '';
  };
  client = {
    url = mkOption {
      type = address "https?";
      readOnly = true;
      description = "API address from `settings.server-url`, or null when it is unset.";
    };
    cacheUrl = mkOption {
      type = address "(https?|s3)";
      readOnly = true;
      description = "Address for Nix substitutions, from `settings.cache-url`. With a read proxy it falls back to the API address. Null when neither is available.";
    };
    publicKeys = mkOption {
      type = types.listOf (types.strMatching "[^:[:space:]]+:[a-zA-Z0-9+/]{43}=");
      default = [];
      apply = keys: let
        unique = lib.unique keys;
      in
        assert lib.assertMsg (lib.allUnique (map (key: lib.head (lib.splitString ":" key)) unique)) "Give different Nix signing keys distinct names in idr.niks3.client.publicKeys."; unique;
      description = ''
        Public signing keys for readers and builders. Each generated Nix
        signer includes its current, prepared and retained keys. Add public
        keys for manual signers here, in Nix's `name:base64` format.
      '';
    };
  };
  reader = mkOption {
    type = types.attrsOf (types.listOf types.str);
    readOnly = true;
    description = "Additive `nix.settings` for a reader of this cache. Supply credentials on the reader itself.";
  };
  settings = mkOption {
    inherit (flags) type;
    default = {};
    example = lib.literalExpression ''
      {
        server-url = "https://cache.example.com";
        db = "postgresql://cache@postgres.internal.example.com/cache?sslmode=verify-full";
        s3-endpoint = "objects.internal.example.com:443";
        s3-bucket = "cache";
        s3-access-key = "cache";
        s3-secret-key-path = config.idr.secrets.cache-s3-secret;
        api-token-path = config.idr.secrets.cache-admin;
        enable-read-proxy = true;
      }
    '';
    description = ''
      Flags of `niks3-server`, by their names without the leading dashes. A
      list repeats the flag and `null` leaves it out. A flag that names a
      file also takes a secret, or a Nix path for a public file. IDR sets
      `http-addr`, and `oidc-config` when `oidc` names a provider.
    '';
  };
  oidc = oidc.option;
  gc = {
    enable = mkOption {
      type = types.bool;
      default = true;
      description = "Run scheduled garbage collection locally. On the mesh only the replica holding the `gc` lease runs it.";
    };
    schedule = mkOption {
      type = types.nonEmptyStr;
      default = "daily";
      description = "When to collect, as a systemd calendar expression.";
    };
    randomizedDelaySec = mkOption {
      type = types.ints.unsigned;
      default = 1800;
      description = "Longest random delay, in seconds, after the schedule fires.";
    };
    settings = mkOption {
      inherit (flags) type;
      default = {};
      example = {older-than = "168h";};
      description = ''
        Flags of `niks3 gc`, given as `settings` are. By default `server-url`
        is this machine's server and `auth-token-path` its `api-token-path`.
        With `settings.tls-cert`, that server is `https://[::1]`: its
        certificate also names the IP address `::1`, and `ca-cert` names its
        CA unless the system trusts it.
        Keep `failed-uploads-older-than` above five hours, the lifetime of an
        upload URL.
      '';
    };
  };
}
