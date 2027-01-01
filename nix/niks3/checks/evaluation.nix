top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
    secret = name: {
      path = "/run/niks3-test/${name}";
      group = "root";
      restartTarget = "test-${name}-restart.target";
      reloadTarget = "test-${name}-reload.target";
    };
    base = {
      imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd telemetry;};
      idr.mesh = {
        enable = true;
        etcd.main = {
          ipv6Prefix = "fd00:1234:5678";
          endpoint = "http://main.etcd.internal:1023";
          username = "mesh";
          password.exec = "printf synthetic-etcd-password";
        };
      };
      system.stateVersion = "26.11";
    };
    sops = key: {
      sopsFile = ./fixtures/secrets.enc.json;
      format = "json";
      inherit key;
    };
    signingFile = ./fixtures/signing.enc.json;
    trust = (lib.importJSON signingFile).after_trust_unencrypted;
    manual = "shared.example.test-2:RkClDwvfixdOwourBI4UD9hudE3xfU5EBQcMFUVuRV8=";
    shared = {
      imports = [top.self.modules.service.niks3];
      idr.mesh.id = "111111111111";
      idr.envoy.gateways.public = {
        id = "333333333333";
        psk = sops "cache-ingress-psk";
      };
      idr.niks3 = {
        ingress.gateways = ["public"];
        settings = {
          server-url = "https://shared.example.test";
          db-file = secret "db";
          s3-endpoint = "objects.internal:9000";
          s3-bucket = "test-cache";
          s3-access-key = "test-access-key";
          s3-secret-key-path = secret "s3";
          api-token-path = secret "admin";
          sign-key-path = [(secret "signer")];
          enable-read-proxy = true;
          cache-priority = 20;
          max-nar-size = null;
        };
        oidc.providers.humans = {
          issuer = "https://auth.example.test";
          audience = "https://shared.example.test";
          bearer_token_file = secret "discovery";
          rules = [
            {
              bound_claims.groups = ["developers"];
              scopes = ["read"];
            }
          ];
        };
        signingKeys."shared.example.test-2" = secret "next-signer";
        client.publicKeys = [manual];
        gc.settings.older-than = "168h";
      };
    };
    personal = {
      imports = [top.self.modules.service.niks3];
      idr.mesh.id = "222222222222";
      idr.niks3 = {
        port = 5752;
        databasePassword = secret "db-password";
        settings = {
          db = "postgresql://alice@db.example.test/alice";
          s3-endpoint = "objects.internal:9000";
          s3-bucket = "alice";
          s3-use-iam = true;
          api-token-path = sops "alice-ingress-psk";
        };
      };
    };
    machine = modules:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {inherit (top) inputs;};
        modules = [base] ++ modules;
      }).config;
    absent = machine [top.self.modules.nixos.niks3-upload];
    both = machine [{system.services = {inherit shared personal;};}];
    external = machine [
      {
        system.services.personal = {
          imports = [personal];
          idr.niks3.settings = {
            sign-program = "/run/sign";
            sign-public-key = [manual];
          };
        };
      }
    ];
    secure = machine [
      {
        system.services.personal.imports = [
          personal
          {
            idr.niks3.settings = {
              tls-cert = secret "cert";
              server-url = "https://cache.example.test:5752";
              cache-url = "https://read.example.test/public";
              sign-key-path = {
                sopsFile = signingFile;
                key = "after";
                generate.nixSigningKey.name = "niks3-mesh-test";
              };
            };
          }
        ];
      }
    ];
    builder = machine [
      {
        imports = [top.self.modules.nixos.nix-grpc-store];
        system.services.store = {
          imports = [top.self.modules.service.nix-grpc-store];
          idr.mesh.id = "555555555555";
          idr.nix-grpc-store.niks3 =
            secure.system.services.personal.idr.niks3.client
            // {
              tokenFile = secret "publisher";
              cacheCredentials.password = secret "reader";
            };
        };
      }
    ];
    invalid = overrides: machine [{system.services.shared.imports = [shared {idr.niks3 = overrides;}];}];
    uploads = {
      imports = [top.self.modules.nixos.niks3-upload];
      idr.niks3-upload.targets = {
        releases = {
          derivationPattern = "-project-release[.]drv$";
          settings = {
            server-url = "https://shared.example.test";
            auth-token-path = secret "publisher";
          };
        };
        everything.settings = {
          server-url = "https://alice.example.test/cache-writer/";
          client-cert = secret "publisher-cert";
          client-key = secret "publisher-key";
          ca-cert = ./fixtures/secrets.enc.json;
          verify-s3-integrity = true;
          drain-timeout = null;
          auth-token-path = sops "cache-ingress-psk";
        };
      };
    };
    uploader = overrides: machine [uploads overrides];
    failure = config: needle:
      lib.any
      (item: !item.assertion && lib.hasInfix needle item.message)
      config.assertions;
    args = both.system.services.shared.process.argv;
    server = both.systemd.services.shared;
    gc = both.systemd.services.shared-gc;
    noGC = invalid {gc.enable = false;};
    credentials = "/run/credentials/shared.service";

    # A cache on the mesh, one outside it and upload queues, on a machine with
    # a collector.
    monitored = module:
      machine [
        (lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})
        uploads
        {
          idr.network.namespaces.cache = {};
          system.services = {
            shared.imports = [shared module];
            personal.imports = [
              (personal
                // {
                  idr = {
                    inherit (personal.idr) niks3;
                    network.join = "cache";
                    telemetry.alerts.idr-niks3.rules.IdrNiks3UploadsSkipped.enable = true;
                  };
                })
              module
            ];
          };
        }
      ];
    tested = monitored ./alert-tests.nix;
    # The groups as the rulers get them, with their enabled rules.
    alertGroups = config: source:
      lib.filterAttrs (name: _: lib.hasPrefix "idr-niks3" name)
      config.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.${source}.alerts;
    alertNames = group: map (rule: rule.alert) group.group.rules;
    # promtool passes a rule that no test names.
    untested = lib.concatMap (source:
      lib.concatLists (lib.mapAttrsToList (name: group: let
        tests = lib.concatMap (test: test.alert_rule_test) tested.system.services.${source}.idr.telemetry.alerts.${name}.tests;
        expects = fires: alert: lib.any (test: test.alertname == alert && (test.exp_alerts != []) == fires) tests;
      in
        map (alert: "${source}.${name}.${alert}") (lib.filter (alert: !(expects true alert && expects false alert)) (alertNames group)))
      (lib.filterAttrs (_: group: group.language == "promql") (alertGroups tested source)))) ["shared" "personal"];
    alertVerification = language:
      lib.findFirst (check: check.name == "idr-telemetry-alerts-${language}")
      (throw "A machine that collects must check the ${language} alerts of niks3.")
      tested.system.checks;
    upload = name: (uploader {}).systemd.services."idr-niks3-upload-${name}";
  in {
    checks.niks3-evaluation = assert !(absent.systemd.services ? shared);
    assert lib.elem "idr-niks3-upload-releases.service" (uploader {}).idr.telemetry.sources.idr-niks3-upload.units;
    assert !failure both "idr.niks3";
    assert both.system.services.shared.idr.telemetry.metrics.niks3.tcp.address == "::1";
    assert both.system.services.personal.idr.telemetry.metrics.niks3.tcp.port == 5752;
    assert both.system.services.personal.idr.telemetry.metrics.niks3.tcp.tls == null;
    assert secure.system.services.personal.idr.telemetry.metrics.niks3.tcp.tls.serverName == "cache.example.test";
    assert both.system.services.personal.idr.niks3.client.cacheUrl == null;
    assert external.system.services.personal.idr.niks3.client.publicKeys == [manual];
    assert both.system.services.shared.idr.niks3.reader
    == {
      extra-substituters = ["https://shared.example.test"];
      extra-trusted-public-keys = [manual];
    };
    assert secure.system.services.personal.idr.niks3.client
    == {
      url = "https://cache.example.test:5752";
      cacheUrl = "https://read.example.test/public";
      publicKeys = trust;
    };
    assert builder.nix.settings.extra-substituters == ["https://read.example.test/public"];
    assert builder.nix.settings.extra-trusted-public-keys == trust;
    assert builder.nix.settings.netrc-file == builder.system.services.store.idr.secrets.niks3-netrc.path;
    assert !(lib.any (entry: entry.reader && entry.file == signingFile) builder.idr.secrets-sops-files);
    assert lib.hasSuffix "/bin/niks3-server" (lib.head args);
    assert builtins.elem "--http-addr=[::]:5751" args;
    assert builtins.elem "--s3-access-key=test-access-key" args;
    assert builtins.elem "--enable-read-proxy=true" args;
    assert builtins.elem "--cache-priority=20" args;
    assert builtins.elem "--db-file=${credentials}/db-file" args;
    assert builtins.elem "--sign-key-path=${credentials}/sign-key-path-0" args;
    assert builtins.elem "--sign-key-path=${credentials}/sign-key-path-1" args;
    assert lib.any (lib.hasPrefix "--oidc-config=/nix/store/") args;
    assert !lib.any (lib.hasPrefix "--max-nar-size") args;
    assert builtins.elem "api-token-path:/run/niks3-test/admin" server.serviceConfig.LoadCredential;
    assert lib.any (lib.hasSuffix ":/run/niks3-test/signer") server.serviceConfig.LoadCredential;
    # A key by its name is generated from the key alone.
    assert lib.any (lib.hasInfix ":/run/idr-secrets/svc-shared--niks3-signing-key-") server.serviceConfig.LoadCredential;
    assert failure (invalid {signingKeys."a:b" = secret "next-signer";}) "no colon";
    assert lib.any (lib.hasSuffix "-bearer_token_file:/run/niks3-test/discovery") server.serviceConfig.LoadCredential;
    assert builtins.elem {
      service = "shared";
      target = "test-discovery-restart.target";
    }
    both.idr.secrets-restarts;
    assert builtins.elem {
      service = "shared";
      target = "test-s3-restart.target";
    }
    both.idr.secrets-restarts;
    assert !lib.any (lib.hasSuffix "-restart.target") (server.partOf ++ server.after);
    assert both.system.services.shared.idr.mesh.healthChecks.ready.http.port == 5751;
    assert both.system.services.shared.idr.mesh.leases == ["gc"];
    assert gc.requisite == ["shared.service"];
    assert (gc.serviceConfig.Restart or "no") == "no";
    assert !(lib.elem "shared-gc.service" server.wants);
    assert lib.elem "-${both.system.services.shared.idr.mesh.sharedDirectory}/leases:/run/idr-mesh/leases" gc.serviceConfig.BindReadOnlyPaths;
    assert gc.serviceConfig.NetworkNamespacePath == "/run/idr-mesh-netns/shared/namespace";
    assert gc.serviceConfig.LoadCredential == ["auth-token-path:/run/niks3-test/admin"];
    assert builtins.match ".*/bin/niks3\"? \"?gc\"? .*" gc.serviceConfig.ExecStart != null;
    assert lib.hasInfix "--auth-token-path=/run/credentials/shared-gc.service/auth-token-path" gc.serviceConfig.ExecStart;
    assert lib.hasInfix "--server-url=http://[::1]:5751" gc.serviceConfig.ExecStart;
    assert lib.hasInfix "--older-than=168h" gc.serviceConfig.ExecStart;
    assert both.systemd.timers.shared-gc.timerConfig.OnCalendar == "daily";
    assert noGC.system.services.shared.idr.mesh.leases == [];
    assert !(noGC.systemd.services ? shared-gc) && !(noGC.systemd.timers ? shared-gc);
    assert builtins.elem "--http-addr=[::]:5752" both.system.services.personal.process.argv;
    # A source written in place of a secret is provided under a name of its own.
    assert lib.any (lib.hasPrefix "api-token-path:/run/secrets/svc-personal--") both.systemd.services.personal.serviceConfig.LoadCredential;
    # The database password reaches the server as a password file.
    assert lib.any (lib.hasPrefix "database-passfile:/run/idr-secrets/svc-personal--") both.systemd.services.personal.serviceConfig.LoadCredential;
    assert both.systemd.services.personal.environment.PGPASSFILE == "/run/credentials/personal.service/database-passfile";
    assert builtins.elem "--db=postgresql://alice@db.example.test/alice" both.system.services.personal.process.argv;
    assert !(server.environment ? PGPASSFILE);
    assert failure (invalid {settings.api-token = "synthetic";}) "as files";
    assert failure (invalid {settings.s3-bucket = lib.mkForce null;}) "settings needs";
    assert failure (invalid {settings.server-url = lib.mkForce null;}) "set settings.server-url";
    assert failure (invalid {settings.tls-cert = secret "certificate";}) "plain HTTP";
    assert failure (invalid {public = true;}) "asks every reader";
    assert failure (invalid {oidc.providers = lib.mkForce {};}) "would serve everyone";
    assert !failure (invalid {
      public = true;
      oidc.providers = lib.mkForce {};
    }) "idr.niks3 (shared)";
    assert failure (invalid {oidc.providers.humans.rules = lib.mkForce [{scopes = ["write"];}];}) "would serve everyone";
    assert failure (invalid {settings.mtls-proxy-header = "X-SSL-Client-Verify";}) "settings.mtls-bound-subject";
    assert !failure (invalid {
      settings.mtls-proxy-header = "X-SSL-Client-Verify";
      settings.mtls-bound-subject = ["CN=operator"];
    }) "settings.mtls-bound-subject";
    assert !failure (uploader {}) "idr.niks3-upload";
    assert builtins.elem (upload "releases").serviceConfig.User (uploader {}).nix.settings.extra-allowed-users;
    assert (upload "releases").serviceConfig.SupplementaryGroups == ["root"] && !((upload "releases").serviceConfig ? LoadCredential);
    # The worker reads its token again while it runs, and restarts for its
    # other secrets.
    assert let
      entries = (uploader {}).idr.secrets-restarts;
    in
      !lib.any (entry: entry.service == "idr-niks3-upload-releases") entries
      && builtins.elem {
        service = "idr-niks3-upload-everything";
        target = "test-publisher-key-restart.target";
      }
      entries;
    assert lib.hasInfix "--server-url=https://shared.example.test" (upload "releases").serviceConfig.ExecStart;
    assert lib.hasInfix "--auth-token-path=/run/niks3-test/publisher" (upload "releases").serviceConfig.ExecStart;
    assert lib.hasInfix "--socket=/run/idr-niks3-upload-releases.sock" (upload "releases").serviceConfig.ExecStart;
    assert lib.hasInfix "--drain-timeout=20s" (upload "releases").serviceConfig.ExecStart;
    assert lib.hasInfix "--client-key=/run/niks3-test/publisher-key" (upload "everything").serviceConfig.ExecStart;
    assert lib.hasInfix "--ca-cert=/nix/store/" (upload "everything").serviceConfig.ExecStart;
    assert lib.hasInfix "--verify-s3-integrity=true" (upload "everything").serviceConfig.ExecStart;
    assert !(lib.hasInfix "--drain-timeout=" (upload "everything").serviceConfig.ExecStart);
    assert lib.hasInfix "--auth-token-path=/run/secrets/" (upload "everything").serviceConfig.ExecStart;
    assert failure (uploader {idr.niks3-upload.targets.releases.settings.server-url = lib.mkForce null;}) "settings needs server-url";
    # Without a collector there are no alerts and no labels for them.
    assert lib.all (service:
      !lib.any (lib.hasPrefix "idr-niks3") (lib.attrNames service.idr.telemetry.alerts)
      && !lib.any (lib.hasPrefix "idr_niks3") (lib.attrNames service.idr.telemetry.labels)) [both.system.services.shared both.system.services.personal];
    assert !(absent.idr.telemetry.sources ? idr-niks3-upload);
    assert (uploader {}).idr.telemetry.sources.idr-niks3-upload.alerts == {};
    # One group serves every target.
    assert lib.mapAttrs (_: alertNames) (alertGroups tested "idr-niks3-upload") == {idr-niks3-upload = ["IdrNiks3UploadFailing" "IdrNiks3UploadPathGone" "IdrNiks3UploadQueueFailing"];};
    assert !failure tested "idr.niks3";
    assert lib.attrNames (alertGroups tested "shared") == ["idr-niks3" "idr-niks3-gc-111111111111" "idr-niks3-logs" "idr-niks3-uploads-111111111111"];
    assert lib.attrNames (alertGroups tested "personal") == ["idr-niks3" "idr-niks3-gc" "idr-niks3-logs" "idr-niks3-uploads"];
    assert !lib.elem "IdrNiks3UploadsSkipped" (alertNames (alertGroups tested "shared").idr-niks3);
    assert lib.assertMsg (untested == []) "These alerts need a test that fires and one that does not. ${lib.concatStringsSep ", " untested}";
    # Without a daily collection only its own group goes, and the others stay
    # as they are on machines that have it.
    assert lib.all (gc: let
      config = monitored {idr.niks3 = {inherit gc;};};
    in
      alertGroups config "shared"
      == removeAttrs (alertGroups tested "shared") ["idr-niks3-gc-111111111111"]
      && alertGroups config "personal" == removeAttrs (alertGroups tested "personal") ["idr-niks3-gc"]
      && !(config.system.services.personal.idr.telemetry.labels ? idr_niks3_gc)) [{enable = false;} {schedule = "weekly";}];
      pkgs.runCommand "niks3-evaluation" {
        alerts = map alertVerification ["promql" "logql"];
      } "touch $out";
  };
}
