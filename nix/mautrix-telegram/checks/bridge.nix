top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.mautrix-telegram = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      common = import ../../ceph/checks/common.nix {inherit top lib;};
      matrixId = "444444444444";
      gatewayId = "555555555555";
      telegramId = "777777777777";
      psk = meshFixture.secret "psk";
      # Telegram's Bot API and the data center where the bridge starts a login.
      botApi = "149.154.167.220";
      dataCenter = "149.154.167.41";
      print = value: "printf %s ${value}";
      tokens = generation: {
        as = "as-fixture-${generation}";
        hs = "hs-fixture-${generation}";
      };
      initial = tokens "initial";
      rotated = tokens "rotated";
      apiHash = "api-hash-fixture";
      pickleKey = "pickle-key-fixture";
      certificate = pkgs.runCommand "telegram-api-certificate" {nativeBuildInputs = [pkgs.openssl];} ''
        mkdir $out
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
          -subj /CN=api.telegram.org -addext subjectAltName=DNS:api.telegram.org \
          -keyout $out/key.pem -out $out/cert.pem
      '';
      bridge = nodes.beta.system.services.telegram;

      candidate = {config, ...}: {
        virtualisation.memorySize = lib.mkOverride 40 2048;
        security.pki.certificateFiles = ["${certificate}/cert.pem"];
        users.groups.telegram.gid = 15104;
        users.users.telegram = {
          isSystemUser = true;
          uid = 15104;
          group = "telegram";
        };
        system.services = {
          telegram = {config, ...}: {
            imports = [top.self.modules.service.mautrix-telegram top.self.modules.service.envoy-gateways];
            idr.mesh = {
              id = telegramId;
              peers.${matrixId} = {
                inherit psk;
                inbound.http = {
                  proto = "tcp";
                  port = 29317;
                };
              };
            };
            idr.envoy.gateways.edge = {
              id = gatewayId;
              psk.exec = print meshFixture.psk;
              egress = {
                listeners = [];
                # Telegram's data centers are dialed by address.
                forwardProxy = {
                  allowPublic = true;
                  tls = false;
                };
              };
            };
            idr.secrets = {
              as-token.exec = print initial.as;
              hs-token.exec = print initial.hs;
              api-hash.exec = print apiHash;
              pickle-key.exec = print pickleKey;
            };
            services.storage = {
              imports = [nodes.alpha.system.services.ceph.idr.ceph.clients.app.module];
              idr.mesh.id = common.rbdFixture.clientId;
            };
            idr.mautrix-telegram = {
              ha = {
                user = "telegram";
                client = "app";
                image = "rbd/disk";
              };
              settings = {
                homeserver = {
                  address = "http://${matrixId}.mesh:8008";
                  domain = "example.test";
                };
                appservice = {
                  as_token = config.idr.secrets.as-token;
                  hs_token = config.idr.secrets.hs-token;
                };
                network = {
                  api_id = 12345;
                  api_hash = config.idr.secrets.api-hash;
                  proxy = {
                    type = "socks5";
                    address = "127.0.0.1:1080";
                  };
                };
                bridge.permissions."@alice:example.test" = "user";
                encryption = {
                  allow = true;
                  pickle_key = config.idr.secrets.pickle-key;
                };
              };
            };
            systemd.service.after = ["telegram-socks.service"];
          };
          telegram-socks = {
            imports = [top.self.modules.service.gost];
            idr.network.join = "telegram";
            idr.gost.upstream = config.system.services.telegram.idr.envoy.gateways.edge.egress.forwardProxy.url;
          };
        };
        specialisation.rotated.configuration.system.services.telegram.idr.secrets = {
          as-token.exec = lib.mkForce (print rotated.as);
          hs-token.exec = lib.mkForce (print rotated.hs);
        };
      };

      # The gateway reaches public addresses of other machines only.
      telegram = {
        networking.interfaces.eth1.ipv4.addresses = map (address: {
          inherit address;
          prefixLength = 32;
        }) [botApi dataCenter];
        networking.firewall.allowedTCPPorts = [443];
        services.nginx = {
          enable = true;
          virtualHosts."api.telegram.org" = {
            onlySSL = true;
            listenAddresses = [botApi];
            sslCertificate = "${certificate}/cert.pem";
            sslCertificateKey = "${certificate}/key.pem";
            locations."/".return = ''401 '{"ok":false,"error_code":401,"description":"Unauthorized"}' '';
          };
        };
        systemd.services.data-center = {
          wantedBy = ["multi-user.target"];
          serviceConfig = {
            RuntimeDirectory = "data-center";
            ExecStart = "${lib.getExe pkgs.socat} -u TCP4-LISTEN:443,bind=${dataCenter},freebind,reuseaddr,fork OPEN:/run/data-center/received,creat,append";
          };
        };
      };

      homeserver = {
        virtualisation = {
          memorySize = lib.mkOverride 40 5120;
          cores = lib.mkForce 4;
        };
        networking.interfaces.eth1.ipv4.routes = map (address: {
          inherit address;
          prefixLength = 32;
          via = meshFixture.instances.beta.address;
        }) [botApi dataCenter];
        services.dnsmasq = {
          enable = true;
          resolveLocalQueries = false;
          settings = {
            listen-address = "::1";
            bind-interfaces = true;
            no-resolv = true;
            no-hosts = true;
            host-record = "api.telegram.org,${botApi}";
          };
        };
        idr.network.dns.nameservers = ["::1"];
        system.services = {
          ceph = common.rbdFixture.ceph;
          gateway = {
            imports = [top.self.modules.service.envoy bridge.idr.envoy.gateways.edge.module];
            idr.mesh.id = gatewayId;
            idr.forwardProxy.enable = true;
            idr.envoy.httpRedirect.enable = false;
          };
          matrix = {config, ...}: {
            imports = [top.self.modules.service.continuwuity];
            idr.mesh = {
              id = matrixId;
              peers.${telegramId} = {
                inherit psk;
                inbound.http = {
                  proto = "tcp";
                  port = 8008;
                };
              };
            };
            idr.secrets.telegram = bridge.idr.mautrix-telegram.registration pkgs;
            idr.continuwuity.settings.global = {
              server_name = "example.test";
              appservice_registration_files.${bridge.idr.mautrix-telegram.settings.appservice.id} = config.idr.secrets.telegram;
            };
          };
        };
        specialisation.rotated.configuration.system.services.matrix.idr.secrets.telegram =
          lib.mkForce (nodes.beta.specialisation.rotated.configuration.system.services.telegram.idr.mautrix-telegram.registration pkgs);
      };
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "mautrix-telegram";
      nodes = lib.genAttrs ["alpha" "beta" "gamma"] (name: {
        imports =
          [
            (common.machine name)
            (
              if name == "alpha"
              then homeserver
              else candidate
            )
          ]
          ++ lib.optional (name == "beta") telegram;
      });
      testScript =
        meshFixture.script
        + builtins.readFile ../../continuwuity/checks/client.py
        + ''
          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          alpha.succeed("systemctl start ceph", "systemctl restart idr-mesh-declare@ceph")

          api = "/_matrix/client/v3"
          bot = "@telegrambot:example.test"
          url = "http://${telegramId}.mesh:29317"
          mounted = "mountpoint -q /srv/mautrix-telegram-telegram"
          matrix = Matrix(alpha, "matrix")
          bridge = Matrix(alpha, "matrix", url)
          # Ready follows the bridge's own ping through the homeserver.
          ready = inside(f"curl --noproxy '*' -fsS --max-time 5 {url}/_matrix/mau/ready", "matrix")
          bot_token = "123456:" + "bot-token-fixture".ljust(35, "0")

          def switch(*machines):
              for machine in machines:
                  machine.succeed("/run/booted-system/specialisation/rotated/bin/switch-to-configuration test")

          def replied(room, event, expected):
              messages = matrix.request("GET", f"{api}/rooms/{room}/messages?dir=b&limit=100", token=alice)["chunk"]
              later = messages[:[message["event_id"] for message in messages].index(event)]
              return any(message["sender"] == bot and expected in message["content"].get("body", "") for message in later)

          def ask(room, command, expected):
              event = matrix.send(alice, room, command)
              retry(lambda _: replied(room, event, expected), timeout_seconds=30)

          def invite():
              room = matrix.request("POST", f"{api}/createRoom", {"preset": "trusted_private_chat", "is_direct": True, "invite": [bot]}, alice)["room_id"]
              joined = lambda _: bot in matrix.request("GET", f"{api}/rooms/{room}/joined_members", token=alice)["joined"]
              retry(joined, timeout_seconds=30)
              return room

          def as_bot(path, token, status=200):
              # Without a user, the token stands for the registration's sender.
              return matrix.request("GET", f"{api}/{path}?user_id={bot}", token=token, status=status)

          def devices(token):
              return [device["device_id"] for device in as_bot("devices", token)["devices"]]

          storage_units = ["telegram-storage", "telegram-storage-ceph-app", "telegram-storage-ceph-app-attach"]
          bridge_units = ["telegram", "telegram-socks", *storage_units]
          credentials = {
              "initial as_token": "${initial.as}",
              "initial hs_token": "${initial.hs}",
              "rotated as_token": "${rotated.as}",
              "rotated hs_token": "${rotated.hs}",
              "api_hash": "${apiHash}",
              "pickle_key": "${pickleKey}",
              "bot token": bot_token,
          }

          def check_logs(machine, *units):
              for unit in units:
                  journal = machine.succeed(f"journalctl --quiet --no-pager --unit {unit}.service")
                  assert journal, f"{machine.name} has no records of {unit}"
                  leaked = [name for name, value in credentials.items() if value in journal]
                  assert not leaked, f"{unit} on {machine.name} logged {leaked}"

          with subtest("one candidate connects with the generated registration"):
              alpha.wait_until_succeeds(ready, timeout=${toString bridge.idr.mesh.singleton.healthTimeoutSeconds})
              owner, = [machine for machine in (beta, gamma) if machine.execute(mounted)[0] == 0]
              standby = gamma if owner == beta else beta
              standby.fail("systemctl is-active telegram.service")
              assert as_bot("account/whoami", "${initial.as}")["user_id"] == bot
              device = devices("${initial.as}")
              assert len(device) == 1, device

          with subtest("the bot accepts an invitation and answers commands"):
              registration = alpha.succeed("cat /run/continuwuity-matrix/first-account-token").strip()
              alice = matrix.register("alice", "synthetic-alice", registration)
              first = invite()
              ask(first, "help", "This is your management room")

          with subtest("Telegram is reached only through SOCKS and the gateway"):
              for address in ("${botApi}", "${dataCenter}"):
                  owner.fail(inside(f"curl --noproxy '*' -ksS --connect-timeout 3 --max-time 5 https://{address}", "telegram"))
              beta.fail("test -s /run/data-center/received")
              beta.succeed("systemctl stop nginx")
              ask(first, f"login bot {bot_token}", "failed to send request")
              beta.succeed("systemctl start nginx")
              ask(first, f"login bot {bot_token}", "Invalid bot token")
              # The bot redacts the command and leaves the token out of its errors.
              assert bot_token not in json.dumps(matrix.request("GET", f"{api}/rooms/{first}/messages?dir=b&limit=100", token=alice))
              matrix.send(alice, first, "login qr")
              # The connection opens with MTProto's intermediate transport.
              beta.wait_until_succeeds("test \"$(head -c 4 /run/data-center/received | od -An -tx1 | tr -d ' ')\" = eeeeeeee", timeout=30)
              # The owner's journal does not survive its crash. A read just before
              # the crash would give the last write time to reach the disk.
              check_logs(owner, *bridge_units)

          with subtest("a standby recovers what the crashed owner acknowledged"):
              second = invite()
              ask(second, "!tg set-management-room", "Management room updated")
              owner.succeed("test -s /srv/mautrix-telegram-telegram/data/mautrix-telegram.db-wal")
              owner.crash()
              standby.wait_until_succeeds(mounted, timeout=110)
              alpha.wait_until_succeeds(ready, timeout=90)
              ask(second, "help", "This is your management room")
              assert devices("${initial.as}") == device

          with subtest("the returning machine stays off the volume"):
              owner.start()
              owner.wait_for_unit("idr-mesh-netns@telegram.service")
              owner.wait_for_unit("multi-user.target")
              wait_mesh_idle(owner, "telegram")
              owner.fail(mounted)
              owner.fail("systemctl is-active telegram.service")

          with subtest("both sides replace their tokens and keep a queued command"):
              def ping(token, status=200):
                  bridge.request("POST", "/_matrix/app/v1/ping", {"transaction_id": "check"}, token, status)

              ping("${initial.hs}")
              switch(alpha)
              matrix_ready = inside("curl --noproxy '*' -fsS http://[::1]:8008/_matrix/client/versions", "matrix")
              alpha.wait_until_succeeds(matrix_ready, timeout=60)
              as_bot("account/whoami", "${initial.as}", 401)
              ping("${rotated.hs}", 401)
              queued = matrix.send(alice, second, "version")
              switch(standby, owner)
              alpha.wait_until_succeeds(ready, timeout=90)
              ping("${initial.hs}", 401)
              ping("${rotated.hs}")

              def redelivered(_):
                  # Continuwuity retries a failed delivery with a later event.
                  matrix.send(alice, second, "help")
                  return replied(second, queued, "mautrix-telegram")

              retry(redelivered, timeout_seconds=60)
              assert devices("${rotated.as}") == device
              standby.succeed(mounted)
              owner.fail(mounted)

          with subtest("credentials stay out of the logs"):
              check_logs(standby, *bridge_units)
              check_logs(alpha, "matrix", "gateway")
        '';
    });
  };
}
