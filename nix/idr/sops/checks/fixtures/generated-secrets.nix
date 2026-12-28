top: {config, ...}: let
  s = config.idr.secrets;
  sopsFile = ./generated.enc.json;
  manual = top.idr-lib.secretFrom "manual" {inherit sopsFile;};
  verifier = key: let
    source = top.idr-lib.secretSourceOf key;
  in
    assert top.idr-lib.secretSopsFiles [source] == []; source;
  login =
    top.idr-lib.rotatingLogin {
      names = ["service" "service-b" "service-c"];
      retainFor = 172800;
    }
    s.imported;
  vendor = {
    inherit sopsFile;
    key = "token";
    generate.public = true;
    generate.script = ''
      printf '%s %s\n' "$IDR_SLOT" "$IDR_REQUEST_ID" >> .data/vendor-calls
      : "''${VENDOR_API_TOKEN:?missing provider credential}"
      [[ -z "''${SOPS_AGE_KEY_CMD:-}" && -z "''${IDR_SOPS_AGE_KEY_CMD:-}" ]]
      printf '%s-%s' "$VENDOR_API_TOKEN" "$IDR_REQUEST_ID" > "$out"
      printf 'key-%s\n' "$IDR_REQUEST_ID" > "$publicOut"
      if [[ "''${DROP_REPLY:-}" = yes ]]; then
        cat "$out" >&2
        exit 1
      fi
    '';
  };
in
  assert !(builtins.tryEval (top.idr-lib.secretFrom "unsupported" {nextOf = manual;}).path).success; {
    idr.mesh = {
      enable = true;
      etcd.main = {
        ipv6Prefix = "fd11:2222:3333";
        endpoint = "http://127.0.0.1:2379";
        username = "mesh-test";
        password = s.installation;
        authorization = {
          machine = "111111111111";
          authority = top.idr-lib.meshAuthority s.signer;
        };
      };
    };
    idr.secrets = {
      signer = {
        inherit sopsFile;
        generate.ssh.type = "ed25519";
      };
      signerPublic.publicKeyOf = s.signer;
      nextSignerPublic.nextOf = s.signerPublic;
      oldSignerPublic.previousOf = s.signerPublic;
      verify = verifier s.signerPublic;
      verifyNext = verifier s.nextSignerPublic;

      password = {
        inherit sopsFile;
        generate.password.length = 64;
      };
      imported = top.idr-lib.secretSourceOf s.password;
      nextPassword = login.next;
      oldPassword = login.previous;
      loginName.template = login.user;

      cache = {
        inherit sopsFile;
        generate.nixSigningKey.name = "test-cache";
      };
      cachePublic.publicKeyOf = s.cache;
      nextCachePublic.nextOf = s.cachePublic;

      tunnel = {
        inherit sopsFile;
        generate.wireguard = {};
      };
      shared = {
        inherit sopsFile;
        generate.wireguard.psk = true;
      };

      installation = {
        inherit sopsFile;
        generate.random = {
          bytes = 32;
          encoding = "hex";
        };
        rotate = null;
      };

      firstClient = vendor;
      secondClient = vendor;
      nextToken.nextOf = s.firstClient;
    };
  }
