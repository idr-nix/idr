{
  top,
  prefix,
}: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) secretSourceOf;
  cfg = config.idr.imgproxy;
  unit = config.systemd.unitName;

  fixedPart = what:
    mkOption {
      type = types.nullOr top.idr-lib.types.secret;
      default = null;
      description = "The fixed ${what} as a hex string in a runtime secret. Omit when using rotation.";
    };

  pairType = types.submodule {
    options = {
      key = fixedPart "key";
      salt = fixedPart "salt";
      rotation = mkOption {
        default = null;
        description = "Rotate the key and salt together with IDR's generated secrets.";
        type = types.nullOr (types.submodule {
          options = {
            secret = mkOption {
              type = top.idr-lib.types.secret;
              description = "One rotating SOPS secret generated with generate.random.bytes = 64 and hex encoding. Its first 32 bytes are the key and the rest are the salt.";
            };
            maxUrlLifetime = mkOption {
              type = types.ints.unsigned;
              description = "Longest time in seconds an issued URL needs to work. IDR retains the old pair for this long plus two days after promotion. The application controls URL expiry.";
            };
          };
        });
      };
    };
  };

  signer = name: grant: {
    config,
    systemdPackage,
    ...
  }: let
    pair = cfg.signingPairs.${grant.pair};
    own = config.idr.imgproxy-signer.${name};
    pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
    current = "imgproxy-${name}-pair";
    part = field:
      if pair.rotation == null
      then secretSourceOf pair.${field}
      else {
        secrets.PAIR = config.idr.secrets.${current};
        exec = pkgs.writers.writeNu "imgproxy-${field}" (builtins.readFile ./pair.nu
          + ''
            (split-pair $env.PAIR).${field} | save --raw $env.out
          '');
      };
    secrets = [own.key own.salt];
  in {
    _class = "service";
    key = "${toString ./signing.nix}#${unit}#${name}";
    imports = [(lib.modules.importApply ./signer-options.nix top)];
    idr.secrets = lib.mkIf (pair.rotation != null) {
      ${current} = secretSourceOf pair.rotation.secret;
    };
    idr.imgproxy-signer.${name} = {
      inherit (grant) baseUrl;
      key = part "key";
      salt = part "salt";
    };
    idr.secrets-used = secrets;
    idr.secrets-restarts = lib.optionals (own.onChange == "restart") (map (s: s.restartTarget) secrets);
    idr.secrets-reloads = lib.mkIf (own.onChange == "reload") (map (s: s.reloadTarget) secrets);
    systemd.service.serviceConfig.SupplementaryGroups = map (s: s.group) secrets;
  };
in {
  _class = "service";
  key = toString ./signing.nix;
  imports = [(lib.modules.importApply ./signer-options.nix top)];

  options.idr.imgproxy = {
    signingPairs = mkOption {
      type = types.attrsOf pairType;
      default = {};
      description = "Named signing pairs accepted alongside any native IMGPROXY_KEY and IMGPROXY_SALT settings.";
    };
    signers = mkOption {
      type = types.attrsOf (types.submodule ({
        name,
        config,
        ...
      }: {
        options = {
          pair = mkOption {
            type = types.nonEmptyStr;
            description = "Name of the signing pair issued to this application.";
          };
          baseUrl = mkOption {
            type = types.strMatching "https?://[^?#[:space:]]+";
            default = assert lib.assertMsg (cfg.ingress.domain != null) "Set idr.imgproxy.ingress.domain or signers.${name}.baseUrl on ${unit}."; "https://${cfg.ingress.domain}${prefix}";
            defaultText = lib.literalMD "The HTTPS ingress URL including IMGPROXY_PATH_PREFIX.";
            apply = lib.removeSuffix "/";
            description = "URL before the signature, including any path prefix.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = "Import in the signing application for idr.imgproxy-signer.<name> with its URL and current key and salt files.";
          };
        };
        config.module = signer name config;
      }));
      default = {};
      description = "Applications that issue signed image URLs. Importing a grant adds no network access.";
    };
  };

  config.assertions =
    lib.mapAttrsToList (name: pair: {
      assertion =
        if pair.rotation == null
        then pair.key != null && pair.salt != null
        else
          pair.key
          == null
          && pair.salt == null
          && top.idr-lib.rotatingPassword pair.rotation.secret
          && (pair.rotation.secret.generation.generate.random or null)
          == {
            bytes = 64;
            encoding = "hex";
          };
      message = "Give idr.imgproxy.signingPairs.${name} on ${unit} either key and salt or rotation with a rotating 64-byte hex generate.random secret and maxUrlLifetime.";
    })
    cfg.signingPairs
    ++ lib.mapAttrsToList (name: grant: {
      assertion = cfg.signingPairs ? ${grant.pair};
      message = "Unknown signing pair ${grant.pair} for idr.imgproxy.signers.${name} on ${unit}.";
    })
    cfg.signers;
}
