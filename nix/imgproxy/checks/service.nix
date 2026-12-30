top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.imgproxy = pkgs.testers.runNixOSTest ({
      meshFixture,
      autheliaFixture,
      nodes,
      ...
    }: let
      inherit (autheliaFixture) psk ingressId;
      id = "1a6e00000001";
      storage = "1a6e00000002";
      domain = "img.example.test";
      pairs = {
        old = {
          key = "11111111111111111111111111111111";
          salt = "22222222222222222222222222222222";
        };
        next = {
          key = "33333333333333333333333333333333";
          salt = "44444444444444444444444444444444";
        };
      };
      promoted = names: {config, ...}: {
        idr.imgproxy.signingPairs.catalog.rotation.secret.key = lib.mkForce "promoted";
        idr.imgproxy.settings = {
          IMGPROXY_KEY = lib.mkForce (map (name: config.idr.secrets."${name}-key") names);
          IMGPROXY_SALT = lib.mkForce (map (name: config.idr.secrets."${name}-salt") names);
        };
      };
      application = machine: {config, ...}: let
        signer = config.idr.imgproxy-signer.catalog;
      in {
        imports = [machine.system.services.images.idr.imgproxy.signers.catalog.module];
        process.argv = ["${pkgs.pkgsLinux.coreutils}/bin/sleep" "infinity"];
        systemd.service.serviceConfig = {
          DynamicUser = true;
          ExecStartPre = map (file: "${pkgs.pkgsLinux.coreutils}/bin/test -r ${file.path}") [signer.key signer.salt];
          LoadCredential = ["key:${signer.key.path}" "salt:${signer.salt.path}"];
        };
      };
      catalog = nodes.alpha.system.services.catalog.idr;
      retained = lib.any (r: r.key == "pair" && (r.retainFor or 0) == 49 * 3600) nodes.beta.idr.secrets-generators;
    in {
      name = "imgproxy";
      imports = [(lib.modules.importApply ../../authelia/checks/fixture.nix {inherit top;})];
      nodes.alpha.system.services = {
        catalog = application nodes.beta;
        ingress = autheliaFixture.ingress [
          nodes.beta.system.services.images.idr.envoy.gateways.public.module
          autheliaFixture.wildcardSni
        ];
        s3 = lib.modules.importApply ../../testing/s3.nix {
          inherit top psk;
          meshId = storage;
          buckets = ["photos"];
          clients = [id];
        };
      };
      nodes.alpha.specialisation.promoted.configuration.system.services.catalog =
        lib.mkForce (application nodes.beta.specialisation.overlap.configuration);
      nodes.beta = {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        system.services.images = {config, ...}: {
          imports = [top.self.modules.service.imgproxy];
          idr.mesh = {
            inherit id;
            peers.${storage} = {inherit psk;};
          };
          idr.envoy.gateways.public = {
            id = ingressId;
            inherit psk;
            ingress.tlsListeners = ["https"];
          };
          idr.secrets =
            lib.concatMapAttrs (name: pair: {
              "${name}-key".template = pair.key;
              "${name}-salt".template = pair.salt;
            })
            pairs
            // {s3.template = "public-test-secret";};
          idr.imgproxy = {
            # Two generations of the same public test pair, including its
            # prepared and published values, under separate SOPS fields.
            signingPairs.catalog.rotation = {
              secret = {
                sopsFile = ./signing.enc.json;
                key = "pair";
                generate.random.bytes = 64;
              };
              maxUrlLifetime = 3600;
            };
            signers.catalog.pair = "catalog";
            ingress = {
              inherit domain;
              gateways = ["public"];
            };
            settings = {
              IMGPROXY_PATH_PREFIX = "/images/";
              IMGPROXY_KEY = [config.idr.secrets.old-key];
              IMGPROXY_SALT = [config.idr.secrets.old-salt];
              IMGPROXY_ALLOWED_SOURCES = ["s3://photos/public/"];
              IMGPROXY_USE_S3 = true;
              IMGPROXY_S3_ENDPOINT = "http://${storage}.mesh:7070";
              IMGPROXY_S3_REGION = "us-east-1";
              AWS_ACCESS_KEY_ID = "public-test-access";
              AWS_SECRET_ACCESS_KEY = config.idr.secrets.s3;
            };
          };
        };
        specialisation.overlap.configuration.system.services.images = promoted ["old" "next"];
        specialisation.retired.configuration.system.services.images = promoted ["next"];
      };

      testScript = assert !catalog.mesh.enable && catalog.mesh.peers == {} && retained; ''
        ${meshFixture.script}
        import base64
        import hmac
        import struct

        pairs = json.loads('${builtins.toJSON pairs}')
        base = "${catalog.imgproxy-signer.catalog.baseUrl}"
        assert base == "https://${domain}/images"
        curl = ("curl --noproxy '*' --silent --show-error --max-time 10 "
                "--cacert ${autheliaFixture.fixtures}/ca.pem --resolve ${domain}:443:[${autheliaFixture.hosts.alpha}] "
                "--output /tmp/response --write-out '%{http_code}' " + base)

        def encoded(data):
            return base64.urlsafe_b64encode(data).decode().rstrip("=")

        def credentials():
            directory = "/run/credentials/catalog.service"
            assert alpha.succeed(inside(f"ls {directory}", "catalog")).split() == ["key", "salt"]
            return {field: alpha.succeed(inside(f"cat {directory}/{field}", "catalog")).strip()
                    for field in ["key", "salt"]}

        def thumbnail(pair, folder="public"):
            source = encoded(f"s3://photos/{folder}/test.png".encode())
            path = f"/rs:fill:4:4/{source}.png"
            signature = hmac.digest(bytes.fromhex(pair["key"]), bytes.fromhex(pair["salt"]) + path.encode(), "sha256")
            return f"/{encoded(signature)}{path}"

        def status(path):
            return int(beta.succeed(curl + path))

        def check_image(path):
            beta.wait_until_succeeds(curl + path + " | grep -x 200", timeout=60)
            png = base64.b64decode(beta.succeed("base64 /tmp/response"))
            assert png.startswith(b"\x89PNG\r\n\x1a\n")
            assert struct.unpack(">II", png[16:24]) == (4, 4)

        start_all()
        alpha.wait_for_unit("idr-etcd-rbac-main.service")
        alpha.succeed("systemctl start ingress")
        alpha.wait_for_unit("catalog.service")
        beta.wait_for_unit("images.service")
        security = beta.succeed("systemd-analyze security --no-pager --threshold=15 images.service")
        print(security.splitlines()[-1])
        old, new = thumbnail(pairs["old"]), thumbnail(pairs["next"])
        first = credentials()
        original = thumbnail(first)
        with subtest("the signed URL resizes a private 10x10 PNG and only permits the public prefix"):
            for folder in ["public", "private"]:
                beta.wait_until_succeeds(inside(
                    "curl --noproxy '*' --fail --silent --show-error --max-time 5 "
                    "--aws-sigv4 aws:amz:us-east-1:s3 --user public-test-access:public-test-secret "
                    "--upload-file ${pkgs.pkgsLinux.imgproxy.src}/testdata/test1.png "
                    f"http://${storage}.mesh:7070/photos/{folder}/test.png", "images"), timeout=60)
            check_image(old)
            check_image(original)
            assert status(new) == 403
            assert status("/insecure/" + old.split("/", 2)[2]) == 403
            assert status(thumbnail(first, "private")) == 404
            for path in ["/", "/health", "/metrics"]:
                assert status(path) == 404
            beta.succeed(inside("curl -fsS http://127.0.0.1:8081/metrics", "images")
                         + " | grep -E '^imgproxy_processing_duration_seconds_count [1-9]'")

        switch = "/run/booted-system/specialisation/{}/bin/switch-to-configuration test"
        with subtest("the application deploys first and signs with the prepared pair"):
            alpha.succeed(switch.format("promoted"))
            second = credentials()
            assert all(second[field] != first[field] for field in first)
            current = thumbnail(second)
            check_image(current)
            check_image(original)
            assert status(thumbnail(dict(first, salt=second["salt"]))) == 403

        with subtest("both generated pairs work while the native lists rotate"):
            beta.succeed(switch.format("overlap"))
            check_image(current)
            check_image(original)
            check_image(new)
            check_image(old)
            beta.succeed(switch.format("retired"))
            check_image(new)
            assert status(old) == 403

        with subtest("the previous pair expires without another deployment"):
            check_image(original)
            beta.wait_for_unit("idr-secrets-expire.service")
            deadline = json.loads(beta.succeed("cat /run/idr-secrets-expiry.json"))["state"]
            for machine in [alpha, beta]:
                machine.succeed(f"date -s @{deadline // 10**9 + 2}")
            beta.wait_until_succeeds(curl + original + " | grep -x 403", timeout=60)
            check_image(current)
      '';
    });
  };
}
