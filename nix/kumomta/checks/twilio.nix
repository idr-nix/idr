# Two applications and two provider accounts. The mock can withhold a reply
# across a hard kill of kumod, which would otherwise replay the same POST.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs) pkgsLinux;
    ids = {
      reports = "aaaaaaaaaaaa";
      notices = "bbbbbbbbbbbb";
    };
    tls = pkgsLinux.runCommand "twilio-test-cert" {nativeBuildInputs = [pkgsLinux.openssl];} ''
      mkdir "$out"
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
        -subj /CN=fixture -keyout ca.key -out "$out/ca.pem"
      openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -subj /CN=comms.twilio.com -keyout key -out request
      echo subjectAltName=DNS:comms.twilio.com > ext
      openssl x509 -req -in request -CA "$out/ca.pem" -CAkey ca.key -CAcreateserial -days 3650 \
        -extfile ext -out cert
      cat cert key > "$out/server.pem"
    '';
    account = sid: {
      apiKeySid = sid;
      apiKeySecret.exec = "printf %s secret-${sid}";
    };
  in {
    checks.kumomta-twilio = pkgs.testers.runNixOSTest ({meshFixture, ...}: {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "kumomta-twilio";
      nodes.alpha = {
        networking.firewall.trustedInterfaces = ["eth1"];
        services.dnsmasq = {
          enable = true;
          resolveLocalQueries = false;
          settings = {
            listen-address = "192.168.1.1";
            bind-dynamic = true;
            no-resolv = true;
            host-record = ["comms.twilio.com,192.168.1.1"];
          };
        };
        systemd.services.twilio = {
          wantedBy = ["multi-user.target"];
          serviceConfig = {
            ExecStart = "${pkgsLinux.python3}/bin/python3 ${./twilio.py} ${tls}/server.pem";
            RuntimeDirectory = "twilio";
          };
        };
      };
      nodes.beta = {config, ...}: {
        environment.systemPackages = [pkgsLinux.swaks pkgsLinux.sqlite];
        security.pki.certificateFiles = ["${tls}/ca.pem"];
        idr.network.dns.nameservers = ["192.168.1.1"];
        system.services =
          lib.mapAttrs (name: id: {
            imports = [config.system.services.mail.idr.kumomta.clients.${name}.module];
            idr.mesh.id = id;
            process.argv = ["${pkgsLinux.coreutils}/bin/sleep" "infinity"];
            systemd.service.serviceConfig.DynamicUser = true;
          })
          ids
          // {
            mail = {
              imports = [top.self.modules.service.kumomta];
              idr.mesh.id = "eeeeeeeeeeee";
              idr.dataDirs.default.path = "/data/mail";
              idr.network.links.physical.routes.smtp.enable = false;
              idr.kumomta = {
                hostname = "mail.example.test";
                clients =
                  lib.mapAttrs (name: id: {
                    meshId = id;
                    psk.exec = "printf %s ${meshFixture.psk}";
                    senders = ["${name}@example.test"];
                  })
                  ids;
                twilio = {
                  "transactional.invalid" = account "primary";
                  "alerts.invalid" = account "secondary";
                };
                queues.queue = {
                  default = {
                    routing_domain = "transactional.invalid";
                    retry_interval = "2 seconds";
                  };
                  "*".notices.routing_domain = "alerts.invalid";
                };
              };
            };
          };
        specialisation.rotate.configuration.system.services.mail.idr.kumomta = {
          twilio."transactional.invalid" = lib.mkForce (account "rotated");
          queues.queue.default.routing_domain = lib.mkForce "alerts.invalid";
        };
      };
      testScript = meshFixture.script + builtins.readFile ./twilio-test.py;
    });
  };
}
