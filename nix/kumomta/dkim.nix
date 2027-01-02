top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.kumomta;
  owner = domain: selector: "${selector}._domainkey.${domain}";
  keys = lib.concatLists (lib.mapAttrsToList (domain: selectors:
    lib.mapAttrsToList (selector: key:
      key
      // {
        inherit domain selector;
        name = owner domain selector;
      })
    selectors)
  cfg.dkimKeys);
  active = lib.filter (key: key.sign) keys;

  # The script runs in the owning checkout, which can be on a different
  # architecture from any mail gateway. Use the rotation command's tools.
  generate = algo: let
    ed = algo == "ed25519";
  in
    lib.escapeShellArgs [
      "nu"
      "-n"
      "--no-std-lib"
      "-c"
      ''
        ^openssl genpkey -algorithm ${
          if ed
          then "ED25519"
          else "RSA -pkeyopt rsa_keygen_bits:2048"
        } -out $env.out
        # Ed25519 publishes the raw key, after the 12-byte SubjectPublicKeyInfo header.
        ^openssl pkey -in $env.out -pubout -outform DER | into binary | ${lib.optionalString ed "bytes at 12.. | "}encode base64 | save --raw $env.publicOut
      ''
    ];
  public = key:
    if key.privateKey.source.rotationKey.publicId or false
    then assert lib.assertMsg (key.publicKey == null) "Omit publicKey for the generated DKIM pair ${key.name}."; key.privateKey.publicKey
    else assert lib.assertMsg (key.publicKey != null) "Give DKIM selector ${key.name} a publicKey or generate the key pair."; key.publicKey;
  validName = name: lib.all (part: builtins.match "[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?" part != null) (lib.splitString "." name);
  validKey = key: let
    value = public key;
  in
    builtins.isString value
    && builtins.match "[A-Za-z0-9+/]+={0,2}" value != null
    && lib.mod (lib.stringLength value) 4 == 0
    && (key.algo != "ed25519" || builtins.match "[A-Za-z0-9+/]{43}=" value != null);
  # DNS TXT strings are at most 255 bytes each. A verifier concatenates
  # the strings within a single record, not separate records in an RRset.
  txt = value: lib.concatStringsSep " " (lib.genList (i: builtins.toJSON (builtins.substring (i * 255) 255 value)) (builtins.div (lib.stringLength value + 254) 255));
  record = key: {
    name = "${key.name}.";
    inherit (key) ttl;
    type = "TXT";
    records = [
      (txt "v=DKIM1; k=${
        if key.algo == "ed25519"
        then "ed25519"
        else "rsa"
      }; p=${public key}")
    ];
  };
in {
  _class = "service";
  key = toString ./dkim.nix;
  imports = [
    top.self.modules.service.dns-records
    (top.idr-lib.blockSecretRotation "Rotate DKIM keys by publishing a fresh selector before switching signing." (map (key: key.privateKey) keys))
  ];

  options.idr.kumomta.dkimKeys = mkOption {
    default = {};
    description = "DKIM key pairs by sending domain and selector. Each offers its public TXT record in idr.dns.records under its owner name without a trailing dot.";
    type = types.attrsOf (types.attrsOf (types.submodule ({
      name,
      config,
      options,
      ...
    }: let
      # name is the selector. Its parent in the option path is the domain.
      domain = lib.head (lib.takeEnd 3 options.privateKey.loc);
    in {
      options = {
        sign = lib.mkEnableOption "signing mail from this domain with this selector";
        algo = mkOption {
          type = types.enum ["sha256" "ed25519"];
          default = "sha256";
          description = "KumoMTA signing algorithm, sha256 for RSA or ed25519 for Ed25519.";
        };
        ttl = mkOption {
          type = types.ints.u32;
          default = 300;
          description = "Time to live in seconds of the selector's DNS record.";
        };
        generate = lib.mkEnableOption "one-time generation of the private and public key in a JSON SOPS file with idr-rotate-keys";
        privateKey = mkOption {
          type = top.idr-lib.types.secret;
          description = "Private signing key in PEM format. For generation set sopsFile. The SOPS field defaults to the DNS owner name.";
        };
        publicKey = mkOption {
          type = types.nullOr types.nonEmptyStr;
          default = null;
          description = "Base64 public key for the p= tag of an existing key pair. Leave unset for a paired generator.";
        };
      };
      config.privateKey = let
        pair = {
          public = true;
          script = generate config.algo;
        };
      in
        lib.mkIf config.generate {
          key = lib.mkDefault (owner domain name);
          generate = pair;
          # The script asks no provider.
          lab.generate = pair;
          rotate = null;
        };
    })));
  };

  config = {
    assertions =
      [
        {
          assertion =
            lib.all (k: validName k.domain && validName k.selector && lib.stringLength k.name <= 253) keys
            && lib.allUnique (map (k: lib.toLower k.name) keys);
          message = "Use distinct DKIM selector names and sending domains made of DNS labels without a trailing dot.";
        }
        {
          assertion = lib.allUnique (map (k: lib.toLower k.domain) active);
          message = "Choose at most one signing DKIM selector per domain. Leave sign off for additional published keys.";
        }
        {
          assertion = active == [] || (cfg.dkim.base.vault_mount or null) == null;
          message = "KumoMTA reads dkimKeys from local files. Omit dkim.base.vault_mount for these signing keys.";
        }
      ]
      ++ map (key: {
        assertion = validKey key;
        message = "Supply the base64 DKIM public key for ${key.name}, without its p= prefix.";
      })
      keys;

    idr.dns.records = lib.listToAttrs (map (k: lib.nameValuePair k.name (record k)) keys);
    idr.kumomta.dkim = lib.mkIf (active != []) {
      domain = lib.listToAttrs (map (key:
        lib.nameValuePair (lib.toLower key.domain) {
          inherit (key) selector algo;
          filename = key.privateKey;
        })
      active);
    };
  };
}
